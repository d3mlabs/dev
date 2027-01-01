# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "pathname"
require "tmpdir"
require "support/fixture_github"
require "support/plan_pull_requests"
require "support/reach_facts"

transform!(RSpock::AST::Transformation)
class Dev::Plan::LocalStoreTest < Minitest::Test
  include ReachFacts

  READ_AT = "2026-12-29T03:20:14Z"
  UPDATED_AT = "2026-12-19T09:15:02Z"
  RATE_LIMIT = { "cost" => 4, "remaining" => 4990, "resetAt" => "2026-12-29T13:00:00Z" }.freeze
  ONE_PAGE = { "hasNextPage" => false, "endCursor" => nil }.freeze

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/plans")
  end

  # One issue of the fixture, in the domain's words: what both stores
  # must read it as.
  def issue(text, title: "Issue #{text}", parent: nil, blocked_by: [], sub_issues: [], labels: [], assignees: [], closure: nil,
    pull_request: nil, author: "maintainer")
    {
      ref: ref(text), title: title, body: "# #{title}\n\nProse of #{text}.\n", parent: parent && ref(parent),
      blocked_by: blocked_by.map { |blocker| ref(blocker) }, sub_issues: sub_issues.map { |child| ref(child) },
      labels: labels, assignees: assignees, closure: closure, pull_request: pull_request, author: author,
    }
  end

  # The plan the two stores are compared over: a root of four nodes in
  # dev — one done, one built with a PR whose workflow patch waits, one
  # blocked by it and by a node of another, held plan, one blocked by an
  # issue nobody can read — the other plan, and its one node.
  def fixture
    patch_pr = PlanPullRequests.pull_request(
      url: "https://github.com/d3mlabs/dev/pull/402", head: "ai/2-stream", title: "Chunk streaming",
      labels: [Dev::Plan::PullRequest::WORKFLOWS_PATCH_LABEL],
      patch_comment: "https://github.com/d3mlabs/dev/pull/402#issuecomment-7",
    )
    [
      issue("plans#9", title: "Carve system", sub_issues: %w[dev#1 dev#2 dev#3 dev#4], labels: ["held"], author: "JPDuchesne"),
      issue("dev#1", title: "Mesh format", parent: "plans#9", closure: Dev::Plan::Closure::Completed),
      issue("dev#2", title: "Chunk streaming", parent: "plans#9", blocked_by: %w[dev#1], pull_request: patch_pr),
      issue("dev#3", title: "Grant the bot read", parent: "plans#9", blocked_by: %w[dev#2 plans#70], labels: ["manual"], assignees: ["jpduchesne"]),
      issue("dev#4", title: "Publish", parent: "plans#9", blocked_by: %w[other/private#99]),
      issue("plans#8", title: "Other plan", sub_issues: %w[plans#70], labels: ["held"]),
      issue("plans#70", title: "Other node", parent: "plans#8"),
    ]
  end

  # --- GitHub's side: the fixture as the store's GraphQL queries return it ---

  def github_issue(facts)
    {
      "number" => facts[:ref].number, "title" => facts[:title], "body" => facts[:body],
      "state" => facts[:closure].nil? ? "OPEN" : "CLOSED",
      "stateReason" => facts[:closure].nil? ? nil : facts[:closure].serialize.upcase,
      "updatedAt" => UPDATED_AT, "author" => { "login" => facts[:author] },
      "repository" => { "nameWithOwner" => facts[:ref].owner_repo },
      "labels" => { "nodes" => facts[:labels].map { |name| { "name" => name } } },
      "assignees" => { "nodes" => facts[:assignees].map { |login| { "login" => login } } },
      "parent" => facts[:parent] && { "number" => facts[:parent].number, "repository" => { "nameWithOwner" => facts[:parent].owner_repo } },
      "subIssuesSummary" => { "total" => facts[:sub_issues].size },
      "subIssues" => facts[:sub_issues].map { |child| [child.owner_repo, child.number] },
      "blockedBy" => { "pageInfo" => ONE_PAGE, "nodes" => facts[:blocked_by].map { |b| { "number" => b.number, "repository" => { "nameWithOwner" => b.owner_repo } } } },
      "closedByPullRequestsReferences" => { "pageInfo" => ONE_PAGE, "nodes" => [facts[:pull_request]].compact.map { |pr| github_pull_request(pr) } },
    }
  end

  def github_pull_request(pull_request)
    {
      "number" => pull_request.ref.number, "title" => pull_request.title, "url" => pull_request.url,
      "body" => "Fixes #2\n\n#{pull_request.patch_comment && Dev::Plan::WorkflowsPatch.pointer(pull_request.patch_comment)}",
      "merged" => pull_request.merged?, "state" => pull_request.merged? ? "MERGED" : "OPEN", "headRefName" => pull_request.head,
      "mergeable" => Dev::Plan::GitHubStore::MERGEABILITY.key(pull_request.mergeable),
      "repository" => { "nameWithOwner" => pull_request.ref.owner_repo },
      "labels" => { "pageInfo" => ONE_PAGE, "nodes" => pull_request.labels.map { |name| { "name" => name } } },
      "commits" => { "nodes" => [{ "commit" => { "statusCheckRollup" => { "state" => Dev::Plan::GitHubStore::CHECKS.key(pull_request.checks) } } }] },
    }
  end

  def github_store(issues)
    pull_requests = issues.filter_map { |facts| facts[:pull_request] }.map { |pr| github_pull_request(pr) }
    executor = FixtureGitHub.new(
      issues: issues.map { |facts| github_issue(facts) }, pull_requests: pull_requests, rate_limit: RATE_LIMIT,
      sub_issues: 50, blockers: 100, pull_requests_page: 2, labels: 3,
    )
    Dev::Plan::GitHubStore.new(executor: executor)
  end

  # --- The machine's side: the fixture as the files `dev plan pull` writes for each ref ---

  def node_facts_of(facts)
    Dev::Plan::NodeFacts.new(
      read_at: READ_AT, title: facts[:title], closure: facts[:closure], labels: facts[:labels], assignees: facts[:assignees],
      blocked_by: facts[:blocked_by], parent: facts[:parent], sub_issues: facts[:sub_issues], pull_request: facts[:pull_request],
      author: facts[:author], updated_at: UPDATED_AT,
    )
  end

  def plan_file(dir, facts, store: node_facts_of(facts))
    issue_ref = facts[:ref]
    header = Dev::Plan::Header.new(owner_repo: issue_ref.owner_repo, number: issue_ref.number, synced_at: UPDATED_AT, store: store)
    path = dir / "gh-#{issue_ref.owner_repo.split("/").last}-#{issue_ref.number}-#{Dev::Plan::Workspace.slugify(facts[:title])}.plan.md"
    path.write(Dev::Plan::Content.new(header: header, frontmatter: nil, body: facts[:body]).render)
    path
  end

  def write_files(dir, issues)
    issues.each { |facts| plan_file(dir, facts) }
  end

  test "GraphReader and Derivation yield the same graph over GitHubStore (canned GraphQL answers) and LocalStore (the files pull writes)" do
    Given "one plan read off GitHub, and as a directory of the files pull would write for each ref it reaches"
    dir = Pathname.new(Dir.mktmpdir("local-store-test-"))
    issues = fixture
    write_files(dir, issues)
    off_github = Dev::Plan::GraphReader.new(store: github_store(issues))
    off_files = Dev::Plan::GraphReader.new(store: Dev::Plan::LocalStore.new(directory: dir))

    When "walking the plan's reach from each store"
    github_reach = off_github.reach(ref("plans#9"))
    files_reach = off_files.reach(ref("plans#9"))

    Then "one graph: every node's facts, every plan, the upstream closure, the unreadable blocker, and every derived state"
    reach_facts(files_reach) == reach_facts(github_reach)
    derived_facts(files_reach) == derived_facts(github_reach)
    files_reach.nodes.keys.sort_by(&:to_s) == [ref("dev#1"), ref("dev#2"), ref("dev#3"), ref("dev#4"), ref("plans#70"), ref("plans#8"), ref("plans#9")]
    files_reach.unreadable.keys == [ref("other/private#99")]
    derived_facts(files_reach).transform_values(&:first) == {
      ref("plans#9") => Dev::Plan::State::Held,
      ref("dev#1") => Dev::Plan::State::Done,
      ref("dev#2") => Dev::Plan::State::Built,
      ref("dev#3") => Dev::Plan::State::Held,
      ref("dev#4") => Dev::Plan::State::Held,
      ref("plans#8") => Dev::Plan::State::Held,
      ref("plans#70") => Dev::Plan::State::Held,
    }
    files_reach.node(ref("dev#2")).pull_request.standing == Dev::Plan::PullRequest::Standing::Patch

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "fetch is the plan whose root is the file's header and whose nodes are the files its sub_issues name, in that order" do
    Given
    dir = Pathname.new(Dir.mktmpdir("local-store-test-"))
    write_files(dir, fixture)

    When
    plan = Dev::Plan::LocalStore.new(directory: dir).fetch(ref("plans#9"))

    Then
    plan.root.ref == ref("plans#9")
    plan.root.title == "Carve system"
    plan.root.body.text == "# Carve system\n\nProse of plans#9.\n"
    plan.root.held?
    plan.root.sub_issue_count == 4
    plan.root.author == "JPDuchesne"
    plan.root.updated_at == UPDATED_AT
    plan.nodes.map(&:ref) == [ref("dev#1"), ref("dev#2"), ref("dev#3"), ref("dev#4")]
    plan.node(ref("dev#1")).closure == Dev::Plan::Closure::Completed
    plan.node(ref("dev#3")).blocked_by == [ref("dev#2"), ref("plans#70")]
    plan.node(ref("dev#3")).assignees == ["jpduchesne"]
    plan.node(ref("dev#2")).pull_request.url == "https://github.com/d3mlabs/dev/pull/402"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "fetch_leaf is the file's node alone, and a leaf's fetch is a plan of no nodes" do
    Given
    dir = Pathname.new(Dir.mktmpdir("local-store-test-"))
    write_files(dir, fixture)
    store = Dev::Plan::LocalStore.new(directory: dir)

    When
    leaf = store.fetch_leaf(ref("dev#3"))

    Then
    leaf.ref == ref("dev#3")
    leaf.parent == ref("plans#9")
    leaf.manual?
    !leaf.plan?
    store.fetch(ref("dev#3")).leaf?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "open_plans lists the repo's open files that are no one's sub-issue" do
    Given "the fixture, and a closed root beside it"
    dir = Pathname.new(Dir.mktmpdir("local-store-test-"))
    write_files(dir, fixture)
    plan_file(dir, issue("plans#10", title: "Shipped", closure: Dev::Plan::Closure::Completed))

    Expect
    Dev::Plan::LocalStore.new(directory: dir).open_plans("d3mlabs/plans") == [ref("plans#8"), ref("plans#9")]
    Dev::Plan::LocalStore.new(directory: dir).open_plans("d3mlabs/dev") == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "blocking is the files whose blockers name the ref, across plans, the same over both stores; a ref with no file is unreadable" do
    Given "the fixture: dev#2 blocks dev#3, plans#70 of the other plan blocks dev#3 too, nothing names dev#4"
    dir = Pathname.new(Dir.mktmpdir("local-store-test-"))
    write_files(dir, fixture)
    local = Dev::Plan::LocalStore.new(directory: dir)
    github = github_store(fixture)

    Expect
    local.blocking(ref("dev#2")) == [ref("dev#3")]
    local.blocking(ref("plans#70")) == [ref("dev#3")]
    local.blocking(ref("dev#4")) == []
    github.blocking(ref("dev#2")) == local.blocking(ref("dev#2"))
    github.blocking(ref("plans#70")) == local.blocking(ref("plans#70"))
    assert_raises(Dev::Plan::Store::UnreadableError) { local.blocking(ref("plans#11")) }.message == "d3mlabs/plans#11 has no plan file under #{dir}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a ref with no file is unreadable, naming the directory" do
    Given
    dir = Pathname.new(Dir.mktmpdir("local-store-test-"))
    write_files(dir, fixture)

    When
    error = assert_raises(Dev::Plan::Store::UnreadableError) { Dev::Plan::LocalStore.new(directory: dir).fetch(ref("plans#11")) }

    Then
    error.message == "d3mlabs/plans#11 has no plan file under #{dir}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a plan whose sub-issue has no file is unreadable, naming the sub-issue" do
    Given "a plan naming a node nothing pulled"
    dir = Pathname.new(Dir.mktmpdir("local-store-test-"))
    plan_file(dir, issue("plans#9", sub_issues: %w[dev#1]))

    Expect
    assert_raises(Dev::Plan::Store::UnreadableError) { Dev::Plan::LocalStore.new(directory: dir).fetch(ref("plans#9")) }
      .message == "d3mlabs/dev#1 has no plan file under #{dir}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a linked file nothing has pulled since the block was added is unreadable, naming the file and the pull that writes it" do
    Given "a file with the guard's header alone, as `dev plan new` leaves one"
    dir = Pathname.new(Dir.mktmpdir("local-store-test-"))
    path = plan_file(dir, issue("plans#9"), store: nil)

    When
    error = assert_raises(Dev::Plan::Store::UnreadableError) { Dev::Plan::LocalStore.new(directory: dir).fetch_leaf(ref("plans#9")) }

    Then
    error.message == "#{path} carries no readable `store:` block — `dev plan pull d3mlabs/plans#9` writes it"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an unlinked draft beside the pulled files is never a node, and a missing directory holds nothing" do
    Given
    dir = Pathname.new(Dir.mktmpdir("local-store-test-"))
    write_files(dir, fixture)
    (dir / "draft.plan.md").write("# A draft\n")

    Expect
    Dev::Plan::LocalStore.new(directory: dir).open_plans("d3mlabs/plans") == [ref("plans#8"), ref("plans#9")]
    Dev::Plan::LocalStore.new(directory: dir / "absent").open_plans("d3mlabs/plans") == []
    assert_raises(Dev::Plan::Store::UnreadableError) { Dev::Plan::LocalStore.new(directory: dir / "absent").fetch(ref("plans#9")) }
      .message == "d3mlabs/plans#9 has no plan file under #{dir / "absent"}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the directory is read on every call: a file refreshed between two reads answers its new facts" do
    Given "a store over a node, then the node's file refreshed as a driver would after its pass"
    dir = Pathname.new(Dir.mktmpdir("local-store-test-"))
    node = issue("dev#1", title: "Mesh format")
    plan_file(dir, node)
    store = Dev::Plan::LocalStore.new(directory: dir)
    before = store.fetch_leaf(ref("dev#1"))
    plan_file(dir, node.merge(closure: Dev::Plan::Closure::Completed))

    When
    after = store.fetch_leaf(ref("dev#1"))

    Then
    before.open?
    !after.open?

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
