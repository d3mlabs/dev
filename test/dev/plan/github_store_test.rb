# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "json"
require "support/fixture_github"

# Records gh invocations and replays canned responses — a real CommandLine
# subclass, since the store's typed seam takes one.
class RecordingGraphqlExecutor < Dev::Plan::CommandLine
  attr_reader :calls

  def initialize(responses)
    super()
    @responses = responses
    @calls = []
  end

  def capture(*argv, stdin: nil)
    @calls << { argv: argv, stdin: stdin }
    @responses.shift || ["", "unexpected call: #{argv.inspect}", false]
  end
end unless defined?(RecordingGraphqlExecutor)

transform!(RSpock::AST::Transformation)
class Dev::Plan::GitHubStoreTest < Minitest::Test
  Store = Dev::Plan::GitHubStore

  # What GitHub answered the store's own queries, recorded verbatim by
  # bin/record-plan-queries.rb on 2026-12-29 (plans#136): the plan query
  # on d3mlabs/plans#136, the leaf query on d3mlabs/dev#1247, and the
  # sub-issue page query on d3mlabs/plans#50 — the org's one plan larger
  # than a page — from its first page's cursor; and on 2026-12-31
  # (dev#1338) the rework query on d3mlabs/dev#1172, a PR a pass
  # committed to, with one comment. Each holds the request as sent and
  # the response as returned, `rateLimit` included.
  FIXTURES = File.expand_path("../../fixtures/plan", __dir__)
  PLAN_FIXTURE = JSON.parse(File.read(File.join(FIXTURES, "plan.json"))).freeze
  LEAF_FIXTURE = JSON.parse(File.read(File.join(FIXTURES, "leaf.json"))).freeze
  SUB_ISSUES_PAGE_FIXTURE = JSON.parse(File.read(File.join(FIXTURES, "sub_issues_page.json"))).freeze
  REWORK_FIXTURE = JSON.parse(File.read(File.join(FIXTURES, "rework.json"))).freeze

  # What a query costs, as GitHub charged the recorded responses: the
  # number the cost test pins. A page size changed moves it — re-record
  # with bin/record-plan-queries.rb and set it to what GitHub says.
  PLAN_COST = 4
  LEAF_COST = 1
  REWORK_COST = 1

  # `rateLimit` blocks as GitHub answered them — captured samples, never
  # a round number written in: the three recordings', and the open-plans
  # page on d3mlabs/plans of 2026-12-29.
  PLAN_RATE_LIMIT = PLAN_FIXTURE.dig("response", "data", "rateLimit")
  LEAF_RATE_LIMIT = LEAF_FIXTURE.dig("response", "data", "rateLimit")
  SUB_ISSUES_PAGE_RATE_LIMIT = SUB_ISSUES_PAGE_FIXTURE.dig("response", "data", "rateLimit")
  OPEN_PLANS_RATE_LIMIT = { "cost" => 1, "remaining" => 4377, "resetAt" => "2026-12-29T12:22:35Z" }.freeze

  ONE_PAGE = { "hasNextPage" => false, "endCursor" => nil }.freeze

  # An issue object as the GraphQL query returns it; `overrides` replace
  # top-level fields.
  def issue_json(number, repo: "d3mlabs/plans", **overrides)
    {
      "number" => number, "title" => "Issue #{number}", "body" => "# Issue #{number}\n", "state" => "OPEN",
      "stateReason" => nil, "updatedAt" => "2026-12-19T09:15:02Z", "author" => { "login" => "maintainer" },
      "repository" => { "nameWithOwner" => repo },
      "labels" => { "nodes" => [] }, "assignees" => { "nodes" => [] }, "parent" => nil,
      "subIssuesSummary" => { "total" => 0 },
      "blockedBy" => { "pageInfo" => ONE_PAGE, "nodes" => [] },
      "closedByPullRequestsReferences" => { "pageInfo" => ONE_PAGE, "nodes" => [] },
    }.merge(overrides)
  end

  # A PR object as the query's `closedByPullRequestsReferences` returns
  # it — GitHub's vocabulary: `mergeable` MERGEABLE / CONFLICTING /
  # UNKNOWN, the head commit's `statusCheckRollup` with its state, or
  # null on a commit with no checks, the PR's labels by name, and its body.
  def pr_json(number, head:, state: "OPEN", merged: false, repo: "d3mlabs/dev", mergeable: "MERGEABLE", rollup: "SUCCESS", labels: [], body: "")
    {
      "number" => number, "title" => "PR #{number}", "url" => "https://github.com/#{repo}/pull/#{number}", "body" => body,
      "merged" => merged, "state" => state, "headRefName" => head, "mergeable" => mergeable,
      "repository" => { "nameWithOwner" => repo },
      "labels" => { "pageInfo" => ONE_PAGE, "nodes" => labels.map { |name| { "name" => name } } },
      "commits" => { "nodes" => [{ "commit" => { "statusCheckRollup" => rollup.nil? ? nil : { "state" => rollup } } }] },
    }
  end

  # A connection page: the nodes, and the cursor to read on from when
  # there is one.
  def connection(nodes, next_cursor: nil)
    { "pageInfo" => { "hasNextPage" => !next_cursor.nil?, "endCursor" => next_cursor }, "nodes" => nodes }
  end

  def blocker_json(number, repo: "d3mlabs/dev")
    { "number" => number, "repository" => { "nameWithOwner" => repo } }
  end

  # An issue query's answer: the issue object as given — a leaf read's,
  # or a plan read's once `subIssues` is on it.
  def issue_response(issue, rate_limit: LEAF_RATE_LIMIT)
    [JSON.generate("data" => { "rateLimit" => rate_limit, "repository" => { "issue" => issue } }), "", true]
  end

  def plan_response(root, nodes, next_cursor: nil, rate_limit: PLAN_RATE_LIMIT)
    issue_response(root.merge("subIssues" => connection(nodes, next_cursor: next_cursor)), rate_limit: rate_limit)
  end

  # A follow query's answer: the page at `path` under `data`.
  def page_response(path, nodes, next_cursor: nil, rate_limit: SUB_ISSUES_PAGE_RATE_LIMIT)
    data = path.reverse.reduce(connection(nodes, next_cursor: next_cursor)) { |inner, key| { key => inner } }
    [JSON.generate("data" => { "rateLimit" => rate_limit }.merge(data)), "", true]
  end

  # The rework query's answer for a PR (dev#1338): its head commit as
  # GitHub returns it — the author git recorded, the login GitHub ties
  # to the email or null, the message — and its comments.
  def rework_response(name: "dev", email: "dev@d3mlabs", login: nil, message: "dev plan build-node: x\n\nRequested by @JPDuchesne", comments: [],
    rate_limit: REWORK_FIXTURE.dig("response", "data", "rateLimit"))
    commit = { "message" => message, "author" => { "name" => name, "email" => email, "user" => login && { "login" => login } } }
    nodes = comments.each_with_index.map do |body, i|
      { "databaseId" => 9_000_000_001 + i, "url" => "https://github.com/d3mlabs/dev/pull/30#issuecomment-#{9_000_000_001 + i}", "body" => body }
    end
    pull_request = { "commits" => { "nodes" => [{ "commit" => commit }] }, "comments" => { "nodes" => nodes } }
    [JSON.generate("data" => { "rateLimit" => rate_limit, "repository" => { "pullRequest" => pull_request } }), "", true]
  end

  def open_plans_response(numbers_and_parents, cursor, rate_limit: OPEN_PLANS_RATE_LIMIT)
    nodes = numbers_and_parents.map { |(n, parent)| { "number" => n, "parent" => parent && { "number" => parent } } }
    issues = { "pageInfo" => { "hasNextPage" => !cursor.nil?, "endCursor" => cursor }, "nodes" => nodes }
    [JSON.generate("data" => { "rateLimit" => rate_limit, "repository" => { "issues" => issues } }), "", true]
  end

  def recorded(fixture)
    [JSON.generate(fixture.fetch("response")), "", true]
  end

  def request(call)
    JSON.parse(call[:stdin])
  end

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/plans")
  end

  test "fetch posts one GraphQL query for the plan and maps the root and its sub-issues to nodes" do
    Given "a plan whose sub-issue carries every kind of fact"
    child = issue_json(
      7, repo: "d3mlabs/dev", "state" => "CLOSED", "stateReason" => "COMPLETED",
      "labels" => { "nodes" => [{ "name" => "manual" }, { "name" => "held" }] },
      "assignees" => { "nodes" => [{ "login" => "me" }] },
      "parent" => { "number" => 1, "repository" => { "nameWithOwner" => "d3mlabs/plans" } },
      "subIssuesSummary" => { "total" => 2 },
      "blockedBy" => connection([blocker_json(3, repo: "d3mlabs/ai-flow")]),
      "closedByPullRequestsReferences" => connection([
        pr_json(8, head: "ai/7-old", state: "CLOSED"),
        pr_json(9, head: "ai/7-leaf", state: "MERGED", merged: true, mergeable: "UNKNOWN", rollup: nil),
      ]),
    )
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(1, "subIssuesSummary" => { "total" => 1 }), [child])])
    store = Store.new(executor: executor)

    When
    plan = store.fetch(ref("plans#1"))

    Then "the call is gh api graphql with the query and variables on stdin; the plan is the root and its nodes, every fact mapped"
    call = executor.calls.fetch(0)
    call[:argv] == ["gh", "api", "graphql", "--input", "-"]
    request(call)["variables"] == { "owner" => "d3mlabs", "name" => "plans", "number" => 1 }
    request(call)["query"] == Store::PLAN_QUERY
    plan.ref == ref("plans#1")
    plan.root.sub_issue_count == 1
    node = plan.node(ref("dev#7"))
    node.title == "Issue 7"
    node.closure == Dev::Plan::Closure::Completed
    node.manual?
    node.held?
    node.assignees == ["me"]
    node.parent == ref("plans#1")
    node.plan?
    node.blocked_by == [ref("ai-flow#3")]
    node.pull_request == Dev::Plan::PullRequest.new(
      url: "https://github.com/d3mlabs/dev/pull/9", ref: ref("dev#9"), head: "ai/7-leaf", title: "PR 9", merged: true,
      mergeable: Dev::Plan::PullRequest::Mergeability::Unknown, checks: Dev::Plan::PullRequest::Checks::None, labels: [],
    )
    node.author == "maintainer"
    node.updated_at == "2026-12-19T09:15:02Z"
  end

  # plans#136: GitHub prices a query by the pages it declares, so every
  # page is sized to the org's plans and asks `pageInfo` to be read on.
  test "the plan query declares the sized pages, each with pageInfo; the leaf query declares no sub-issue page" do
    Expect
    Store::SUB_ISSUES_PAGE == 50
    Store::PULL_REQUESTS_PAGE == 2
    Store::PULL_REQUEST_LABELS_PAGE == 3
    Store::PLAN_QUERY.include?("rateLimit { cost remaining resetAt }")
    Store::PLAN_QUERY.include?("subIssues(first: 50) { pageInfo { hasNextPage endCursor } nodes { ...NodeFields } }")
    Store::PLAN_QUERY.include?("closedByPullRequestsReferences(first: 2, includeClosedPrs: true) {\n    pageInfo { hasNextPage endCursor }")
    Store::PLAN_QUERY.include?("labels(first: 3) { pageInfo { hasNextPage endCursor } nodes { name } }")
    Store::PLAN_QUERY.include?("blockedBy(first: 100) { pageInfo { hasNextPage endCursor } nodes { number repository { nameWithOwner } } }")
    Store::PLAN_QUERY.include?("commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }")
    Store::PLAN_QUERY.include?("number title url body merged state headRefName mergeable")
    !Store::LEAF_QUERY.include?("subIssues(")
    Store::LEAF_QUERY.include?("rateLimit { cost remaining resetAt }")
    Store::LEAF_QUERY.include?("issue(number: $number) { ...NodeFields }")
    Store::REWORK_QUERY.include?("rateLimit { cost remaining resetAt }")
    Store::REWORK_QUERY.include?("commits(last: 1) { nodes { commit { message author { name email user { login } } } } }")
    Store::REWORK_QUERY.include?("comments(last: 100) { nodes { databaseId url body } }")
    !Store.const_defined?(:TooLargeError)
  end

  # plans#136: the cost is what GitHub charged the recorded response,
  # never a number nobody measured. The request the store sends must be
  # the one recorded, or the recording says nothing about this query.
  test "over the recorded response, the plan query costs #{PLAN_COST} points — the plan of five nodes mapped as GitHub listed them" do
    Given "GitHub's recorded answer to the plan query on d3mlabs/plans#136"
    meter = Dev::Plan::ReadMeter.new
    executor = RecordingGraphqlExecutor.new([recorded(PLAN_FIXTURE)])

    When
    plan = Store.new(executor: executor, meter: meter).fetch(ref("plans#136"))

    Then "the request is the recorded one; the cost is GitHub's; the plan is the five nodes"
    request(executor.calls.fetch(0)) == PLAN_FIXTURE.fetch("request")
    PLAN_FIXTURE.dig("response", "data", "rateLimit", "cost") == PLAN_COST
    meter.budget.cost == PLAN_COST
    executor.calls.size == 1
    plan.root.sub_issue_count == 5
    plan.nodes.map(&:ref) == [ref("dev#1246"), ref("dev#1250"), ref("dev#1248"), ref("dev#1247"), ref("dev#1249")]
    plan.node(ref("dev#1247")).blocked_by == [ref("dev#1246")]
    plan.node(ref("dev#1246")).closure == Dev::Plan::Closure::Completed
    plan.node(ref("dev#1246")).pull_request.merged?
    plan.node(ref("dev#1246")).pull_request.url == "https://github.com/d3mlabs/dev/pull/1254"
  end

  test "over the recorded response, the leaf query costs #{LEAF_COST} point — the node alone, with its parent and edges" do
    Given "GitHub's recorded answer to the leaf query on d3mlabs/dev#1247"
    meter = Dev::Plan::ReadMeter.new
    executor = RecordingGraphqlExecutor.new([recorded(LEAF_FIXTURE)])

    When
    node = Store.new(executor: executor, meter: meter).fetch_leaf(ref("dev#1247"))

    Then
    request(executor.calls.fetch(0)) == LEAF_FIXTURE.fetch("request")
    LEAF_FIXTURE.dig("response", "data", "rateLimit", "cost") == LEAF_COST
    meter.budget.cost == LEAF_COST
    executor.calls.size == 1
    node.ref == ref("dev#1247")
    node.parent == ref("plans#136")
    node.blocked_by == [ref("dev#1246")]
    !node.plan?
    node.pull_request.nil?
    node.title.start_with?("The sized plan query:")
  end

  test "a sub-issue page read on by cursor costs what the first did: over the recorded page of d3mlabs/plans#50, #{PLAN_COST} more" do
    Given "a first page that overflows at plans#50's cursor, then GitHub's recorded answer to the page after it"
    meter = Dev::Plan::ReadMeter.new
    first_page = plan_response(issue_json(50, "subIssuesSummary" => { "total" => 53 }), [], next_cursor: "NTA")
    executor = RecordingGraphqlExecutor.new([first_page, recorded(SUB_ISSUES_PAGE_FIXTURE)])

    When
    plan = Store.new(executor: executor, meter: meter).fetch(ref("plans#50"))

    Then "the follow is the recorded request; the pass paid both pages; the plan carries the page's three nodes"
    request(executor.calls.fetch(1)) == SUB_ISSUES_PAGE_FIXTURE.fetch("request")
    SUB_ISSUES_PAGE_FIXTURE.dig("response", "data", "rateLimit", "cost") == PLAN_COST
    meter.budget.cost == PLAN_COST * 2
    plan.nodes.map(&:ref) == [ref("dev#784"), ref("dev#1032"), ref("plans#125")]
    plan.node(ref("plans#125")).plan?
  end

  # plans#136: a `first:` is a page, never a cap — the hundred-sub-issue
  # refusal is gone, and a plan of any size reads.
  test "a plan whose sub-issues overflow the page is read on by cursor until hasNextPage is false" do
    Given "three pages of sub-issues"
    executor = RecordingGraphqlExecutor.new([
      plan_response(issue_json(1, "subIssuesSummary" => { "total" => 5 }), [issue_json(2), issue_json(3)], next_cursor: "Mg"),
      page_response(Store::SUB_ISSUES_PATH, [issue_json(4), issue_json(5)], next_cursor: "NA"),
      page_response(Store::SUB_ISSUES_PATH, [issue_json(6)]),
    ])

    When
    plan = Store.new(executor: executor).fetch(ref("plans#1"))

    Then "each page after the first is the sub-issue query from the cursor before it, the nodes in GitHub's order"
    plan.nodes.map(&:ref) == [ref("plans#2"), ref("plans#3"), ref("plans#4"), ref("plans#5"), ref("plans#6")]
    executor.calls.map { |call| request(call)["query"] } == [Store::PLAN_QUERY, Store::SUB_ISSUES_QUERY, Store::SUB_ISSUES_QUERY]
    executor.calls.map { |call| request(call)["variables"] } == [
      { "owner" => "d3mlabs", "name" => "plans", "number" => 1 },
      { "owner" => "d3mlabs", "name" => "plans", "number" => 1, "after" => "Mg" },
      { "owner" => "d3mlabs", "name" => "plans", "number" => 1, "after" => "NA" },
    ]
  end

  test "a node's blockers, its closing PRs and a PR's labels that overflow their page are each read on by cursor, under their owner" do
    Given "a leaf with three blockers over two pages, three PRs over two pages, and a PR of four labels over two pages"
    first_pr = pr_json(30, head: "ai/5-x", repo: "d3mlabs/ai-flow", labels: %w[a b c]).merge("labels" => connection([{ "name" => "a" }, { "name" => "b" }, { "name" => "c" }], next_cursor: "Mw"))
    leaf = issue_json(
      5,
      "blockedBy" => connection([blocker_json(1), blocker_json(2)], next_cursor: "Mg"),
      "closedByPullRequestsReferences" => connection([first_pr, pr_json(31, head: "fix/other", state: "CLOSED")], next_cursor: "Mg"),
    )
    executor = RecordingGraphqlExecutor.new([
      issue_response(leaf),
      page_response(Store::BLOCKERS_PATH, [blocker_json(3)]),
      page_response(Store::PULL_REQUESTS_PATH, [pr_json(32, head: "human", state: "MERGED", merged: true)]),
      page_response(Store::PULL_REQUEST_LABELS_PATH, [{ "name" => "d" }]),
    ])

    When
    node = Store.new(executor: executor).fetch_leaf(ref("plans#5"))

    Then "every blocker is an edge; the PR on the node's branch wins with its four labels; a closed, unmerged PR's labels are never read on"
    node.blocked_by == [ref("dev#1"), ref("dev#2"), ref("dev#3")]
    node.pull_request.url == "https://github.com/d3mlabs/ai-flow/pull/30"
    node.pull_request.labels == %w[a b c d]
    executor.calls.map { |call| request(call)["query"] } == [Store::LEAF_QUERY, Store::BLOCKERS_QUERY, Store::PULL_REQUESTS_QUERY, Store::PULL_REQUEST_LABELS_QUERY]
    executor.calls.map { |call| request(call)["variables"] } == [
      { "owner" => "d3mlabs", "name" => "plans", "number" => 5 },
      { "owner" => "d3mlabs", "name" => "plans", "number" => 5, "after" => "Mg" },
      { "owner" => "d3mlabs", "name" => "plans", "number" => 5, "after" => "Mg" },
      { "owner" => "d3mlabs", "name" => "ai-flow", "number" => 30, "after" => "Mw" },
    ]
  end

  test "the reach a walk derives is identical read in one page and read by the sized pages followed by cursor; only the calls differ (plans#136)" do
    Given "a plan of 53 sub-issues with blockers, PRs and labels past every page, a blocker in another plan, a sub-plan blocker, and one nobody can read"
    prs_of_20 = (1..3).map { |n| pr_json(400 + n, head: n == 2 ? "ai/20-sized" : "fix/#{n}", labels: n == 2 ? %w[w x y z] : []) }
    children = (1..53).map do |n|
      issue_json(
        n, repo: "d3mlabs/dev", "parent" => { "number" => 9, "repository" => { "nameWithOwner" => "d3mlabs/plans" } },
        "blockedBy" => connection(
          case n
          when 52 then [blocker_json(51), blocker_json(50), blocker_json(3)]
          when 53 then [blocker_json(70, repo: "d3mlabs/plans"), blocker_json(8, repo: "d3mlabs/plans"), blocker_json(99, repo: "other/private")]
          else []
          end,
        ),
        "closedByPullRequestsReferences" => connection(n == 20 ? prs_of_20 : []),
      )
    end
    root = issue_json(9, "subIssuesSummary" => { "total" => 53 }, "subIssues" => children.map { |child| ["d3mlabs/dev", child.fetch("number")] })
    other_plan = issue_json(8, "subIssuesSummary" => { "total" => 1 }, "subIssues" => [["d3mlabs/plans", 70]])
    other_leaf = issue_json(70, "parent" => { "number" => 8, "repository" => { "nameWithOwner" => "d3mlabs/plans" } })
    github = lambda do |pages|
      FixtureGitHub.new(issues: [root, other_plan, other_leaf, *children], pull_requests: prs_of_20, rate_limit: PLAN_RATE_LIMIT, **pages)
    end
    one_page = github.call(sub_issues: 100, blockers: 100, pull_requests_page: 20, labels: 20)
    sized = github.call(sub_issues: Store::SUB_ISSUES_PAGE, blockers: 2, pull_requests_page: Store::PULL_REQUESTS_PAGE, labels: Store::PULL_REQUEST_LABELS_PAGE)

    When "the same walk over each"
    whole = Dev::Plan::GraphReader.new(store: Store.new(executor: one_page)).reach(ref("plans#9"))
    paged = Dev::Plan::GraphReader.new(store: Store.new(executor: sized)).reach(ref("plans#9"))

    Then "one reach; the sized read followed every overflowing connection by cursor, the one-page read followed none"
    reach_facts(paged) == reach_facts(whole)
    paged.nodes.size == 56
    paged.node(ref("dev#20")).pull_request.labels == %w[w x y z]
    paged.node(ref("dev#53")).blocked_by == [ref("plans#70"), ref("plans#8"), ref("other/private#99")]
    paged.unreadable == { ref("other/private#99") => "other/private#99 cannot be read" }
    queries = ->(executor) { executor.calls.map { |call| request(call)["query"] }.tally }
    queries.call(one_page) == { Store::PLAN_QUERY => 2, Store::LEAF_QUERY => 2 }
    queries.call(sized) == {
      Store::PLAN_QUERY => 2, Store::LEAF_QUERY => 2, Store::SUB_ISSUES_QUERY => 1, Store::BLOCKERS_QUERY => 2,
      Store::PULL_REQUESTS_QUERY => 1, Store::PULL_REQUEST_LABELS_QUERY => 1
    }
  end

  # Every fact of a reach, as values: what "identical" means above.
  def reach_facts(reach)
    {
      root: reach.root, scope: reach.scope, shown: reach.shown, subtree: reach.subtree.to_a, upstream: reach.upstream.to_a,
      checked: reach.checked, unreadable: reach.unreadable,
      nodes: reach.nodes.transform_values { |node| node_facts(node) },
      plans: reach.plans.transform_values { |plan| [node_facts(plan.root), plan.nodes.map { |node| node_facts(node) }] },
    }
  end

  def node_facts(node)
    {
      ref: node.ref, title: node.title, body: node.body.text, closure: node.closure, labels: node.labels, assignees: node.assignees,
      blocked_by: node.blocked_by, pull_request: node.pull_request, parent: node.parent, sub_issue_count: node.sub_issue_count,
      author: node.author, updated_at: node.updated_at,
    }
  end

  test "a deleted account's issue has a null author, read as the ghost (\"\")" do
    Given
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(1, "author" => nil), [])])

    Expect
    Store.new(executor: executor).fetch(ref("plans#1")).root.author == ""
  end

  test "a closed issue reads as #{closure.inspect} when its reason is #{reason.inspect}" do
    Given
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(1, "state" => state, "stateReason" => reason), [])])

    Expect
    Store.new(executor: executor).fetch(ref("plans#1")).root.closure.equal?(closure)

    Where
    state    | reason        | closure
    "OPEN"   | nil           | nil
    "CLOSED" | "COMPLETED"   | Dev::Plan::Closure::Completed
    "CLOSED" | nil           | Dev::Plan::Closure::Completed
    "CLOSED" | "NOT_PLANNED" | Dev::Plan::Closure::NotPlanned
    "CLOSED" | "DUPLICATE"   | Dev::Plan::Closure::NotPlanned
  end

  test "the pass's PR is the one on the node's ai/<n>- branch; else a merged one; else the first open; a closed unmerged one never" do
    Given
    prs = [
      pr_json(1, head: "ai/5-a", state: "CLOSED"),
      pr_json(2, head: "fix/other"),
      pr_json(3, head: "human", state: "MERGED", merged: true),
      pr_json(4, head: "ai/5-b"),
    ]
    picks = prs_subsets.map do |subset|
      executor = RecordingGraphqlExecutor.new([plan_response(issue_json(5, "closedByPullRequestsReferences" => connection(subset.map { |i| prs[i] })), [])])
      Store.new(executor: executor).fetch(ref("plans#5")).root.pull_request&.url
    end

    Expect
    picks == expected

    Where
    prs_subsets | expected
    [[0, 1, 2, 3], [1, 2], [1], [0], []] | ["https://github.com/d3mlabs/dev/pull/4", "https://github.com/d3mlabs/dev/pull/3", "https://github.com/d3mlabs/dev/pull/2", nil, nil]
  end

  # dev#1180: the PR's mergeability and checks ride the same query as the
  # PR — GitHub's `mergeable` and the head commit's `statusCheckRollup`,
  # null on a commit with no checks, which counts as green (`none`).
  test "an open PR reads GitHub's mergeable #{mergeable} and rollup #{rollup.inspect} as #{expected_mergeable.serialize} / #{expected_checks.serialize}" do
    Given "the plan's answer, and the rework query's for a PR whose standing asks it (dev#1338)"
    pr = pr_json(30, head: "ai/5-x", mergeable: mergeable, rollup: rollup)
    responses = [plan_response(issue_json(5, "closedByPullRequestsReferences" => connection([pr])), [])]
    responses << rework_response if reworkable
    executor = RecordingGraphqlExecutor.new(responses)

    When
    pull_request = Store.new(executor: executor).fetch(ref("plans#5")).root.pull_request

    Then "the rework query is sent for a 💥/❌ PR alone"
    pull_request.ref == ref("dev#30")
    pull_request.title == "PR 30"
    pull_request.mergeable == expected_mergeable
    pull_request.checks == expected_checks
    pull_request.base? == base
    executor.calls.size == (reworkable ? 2 : 1)
    pull_request.head_commit.nil? == !reworkable

    Where
    mergeable     | rollup     | expected_mergeable                                | expected_checks                         | base  | reworkable
    "MERGEABLE"   | "SUCCESS"  | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Success | true  | false
    "MERGEABLE"   | nil        | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::None    | true  | false
    "MERGEABLE"   | "PENDING"  | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Pending | false | false
    "MERGEABLE"   | "EXPECTED" | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Pending | false | false
    "MERGEABLE"   | "FAILURE"  | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Failure | false | true
    "MERGEABLE"   | "ERROR"    | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Failure | false | true
    "CONFLICTING" | "SUCCESS"  | Dev::Plan::PullRequest::Mergeability::Conflicting | Dev::Plan::PullRequest::Checks::Success | false | true
    "UNKNOWN"     | "SUCCESS"  | Dev::Plan::PullRequest::Mergeability::Unknown     | Dev::Plan::PullRequest::Checks::Success | false | false
  end

  # dev#1338: a 💥/❌ open PR is read once more — one point — for what the
  # `rework` derivation needs: the head commit and the count comment. A
  # pass's commit is dev's identity naming its requester; a hand's is
  # the login GitHub ties to it, or the name git recorded.
  test "the rework query reads the head commit as #{label} and the count comment among the PR's comments" do
    Given
    pr = pr_json(30, head: "ai/5-x", rollup: "FAILURE")
    comments = ["a review", "#{Dev::Plan::ReworkCount.marker(passes: 2)}\n🔁 rework 2 of 3"]
    executor = RecordingGraphqlExecutor.new([
      plan_response(issue_json(5, "closedByPullRequestsReferences" => connection([pr])), []),
      rework_response(name: name, email: email, login: login, message: message, comments: comments),
    ])

    When
    pull_request = Store.new(executor: executor).fetch(ref("plans#5")).root.pull_request

    Then
    request(executor.calls.fetch(1)) == { "query" => Store::REWORK_QUERY, "variables" => { "owner" => "d3mlabs", "name" => "dev", "number" => 30 } }
    pull_request.head_commit == Dev::Plan::HeadCommit.new(author: author, pass: pass)
    pull_request.rework ==
      Dev::Plan::ReworkCount.new(passes: 2, spent: false, comment_id: 9_000_000_002, comment_url: "https://github.com/d3mlabs/dev/pull/30#issuecomment-9000000002")

    Where
    label                                   | name         | email                  | login        | message                               | author       | pass
    "a pass's, by the requester it names"   | "dev"        | "dev@d3mlabs"          | nil          | "build\n\nRequested by @JPDuchesne"   | "JPDuchesne" | true
    "a hand's, by the login GitHub ties"    | "JP"         | "jp@example.com"       | "JPDuchesne" | "fix the test"                        | "JPDuchesne" | false
    "a hand's, by name when no login"       | "Pat Hand"   | "pat@example.com"      | nil          | "fix the test"                        | "Pat Hand"   | false
    "dev's identity without the trailer"    | "dev"        | "dev@d3mlabs"          | nil          | "a snapshot"                          | "dev"        | false
    "a hand's copying the trailer"          | "Pat Hand"   | "pat@example.com"      | "pathand"    | "mine\n\nRequested by @JPDuchesne"    | "pathand"    | false
  end

  test "a 💥/❌ PR whose comments carry no count reads none; one whose rework answer names no PR or no commit is unreadable (#{label})" do
    Given
    pr = pr_json(30, head: "ai/5-x", mergeable: "CONFLICTING")
    answer = case kind
    when :no_count then rework_response(comments: ["a review"])
    when :no_pr then [JSON.generate("data" => { "rateLimit" => LEAF_RATE_LIMIT, "repository" => { "pullRequest" => nil } }), "", true]
    when :no_commit
      empty = { "commits" => { "nodes" => [] }, "comments" => { "nodes" => [] } }
      [JSON.generate("data" => { "rateLimit" => LEAF_RATE_LIMIT, "repository" => { "pullRequest" => empty } }), "", true]
    end
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(5, "closedByPullRequestsReferences" => connection([pr])), []), answer])

    When
    result = begin
      Store.new(executor: executor).fetch(ref("plans#5")).root.pull_request
    rescue Dev::Plan::Store::UnreadableError => e
      e
    end

    Then
    result.is_a?(Dev::Plan::Store::UnreadableError) == !words.nil?
    words.nil? ? result.rework.nil? : result.message == words

    Where
    label       | kind       | words
    "no count"  | :no_count  | nil
    "no PR"     | :no_pr     | "https://github.com/d3mlabs/dev/pull/30 cannot be read"
    "no commit" | :no_commit | "https://github.com/d3mlabs/dev/pull/30 has no commit on its head"
  end

  test "over the recorded response, the rework query costs #{REWORK_COST} point — d3mlabs/dev#1172's head is a pass's for @JPDuchesne, its one comment no count" do
    Given "GitHub's recorded answer to the rework query on d3mlabs/dev#1172, after a plan whose PR is ❌ red"
    meter = Dev::Plan::ReadMeter.new
    pr = pr_json(1172, head: "ai/1162-a-dispatched-node-s-row-reads-ready-unti", rollup: "FAILURE")
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(5, "closedByPullRequestsReferences" => connection([pr])), []), recorded(REWORK_FIXTURE)])

    When
    pull_request = Store.new(executor: executor, meter: meter).fetch(ref("plans#5")).root.pull_request

    Then
    request(executor.calls.fetch(1)) == REWORK_FIXTURE.fetch("request")
    REWORK_FIXTURE.dig("response", "data", "rateLimit", "cost") == REWORK_COST
    meter.budget.cost == PLAN_COST + REWORK_COST
    pull_request.head_commit == Dev::Plan::HeadCommit.new(author: "JPDuchesne", pass: true)
    pull_request.rework.nil?
  end

  # dev#1181: the PR's labels and body ride the same query; `workflows-patch`
  # on a mergeable, green PR makes it no base until an operator pushes the
  # patch, and the body's pointer names the comment holding it.
  test "an open PR's labels and patch pointer are read with it; `workflows-patch` makes a mergeable green PR no base" do
    Given
    comment = "https://github.com/d3mlabs/dev/issues/5#issuecomment-99"
    body = "Implements it.\n\n#{Dev::Plan::WorkflowsPatch.pointer(comment)}\n\nCloses #5\n"
    pr = pr_json(30, head: "ai/5-x", labels: ["workflows-patch", "enhancement"], body: body)
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(5, "closedByPullRequestsReferences" => connection([pr])), [])])

    When
    pull_request = Store.new(executor: executor).fetch(ref("plans#5")).root.pull_request

    Then
    pull_request.labels == ["workflows-patch", "enhancement"]
    pull_request.workflows_patch?
    pull_request.patch_comment == comment
    pull_request.base? == false
    pull_request.standing == Dev::Plan::PullRequest::Standing::Patch
  end

  test "a PR body without the pointer (ai-flow's, a hand's) reads no patch comment" do
    Given
    pr = pr_json(30, head: "ai/5-x", body: "Implements it.")
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(5, "closedByPullRequestsReferences" => connection([pr])), [])])

    Expect
    Store.new(executor: executor).fetch(ref("plans#5")).root.pull_request.patch_comment.nil?
  end

  test "blocking reads the issues the ref blocks by cursor, in any repo, leaving out one the caller cannot see (GitHub's null)" do
    Given "a node two issues depend on, over two pages, one of them unreadable"
    executor = RecordingGraphqlExecutor.new([
      page_response(Store::BLOCKING_PATH, [blocker_json(3, repo: "d3mlabs/ai-flow"), nil], next_cursor: "Mg"),
      page_response(Store::BLOCKING_PATH, [blocker_json(11)]),
    ])

    When
    dependents = Store.new(executor: executor).blocking(ref("plans#5"))

    Then "every readable dependent is a ref; the first page asks with no cursor, the next from where the first ended"
    dependents == [ref("ai-flow#3"), ref("dev#11")]
    executor.calls.map { |call| request(call)["query"] } == [Store::BLOCKING_QUERY, Store::BLOCKING_QUERY]
    executor.calls.map { |call| request(call)["variables"] } == [
      { "owner" => "d3mlabs", "name" => "plans", "number" => 5, "after" => nil },
      { "owner" => "d3mlabs", "name" => "plans", "number" => 5, "after" => "Mg" },
    ]
  end

  test "a ref GitHub answers NOT_FOUND for is the store's UnreadableError, through #{verb}" do
    Given
    body = JSON.generate("data" => { "repository" => { "issue" => nil } }, "errors" => [{ "type" => "NOT_FOUND", "message" => "Could not resolve to an Issue" }])
    executor = RecordingGraphqlExecutor.new([[body, "gh: Could not resolve", false]])

    Expect
    error = assert_raises(Dev::Plan::Store::UnreadableError) { Store.new(executor: executor).public_send(verb, ref("plans#404")) }
    error.message == "Could not resolve to an Issue"

    Where
    verb         | _
    :fetch       | nil
    :fetch_leaf  | nil
    :blocking    | nil
  end

  test "a repository that resolves with a nil issue is unreadable too, through #{verb}" do
    Given
    executor = RecordingGraphqlExecutor.new([[JSON.generate("data" => { "rateLimit" => PLAN_RATE_LIMIT, "repository" => { "issue" => nil } }), "", true]])

    Expect
    assert_raises(Dev::Plan::Store::UnreadableError) { Store.new(executor: executor).public_send(verb, ref("plans#404")) }.message == "d3mlabs/plans#404 cannot be read"

    Where
    verb         | _
    :fetch       | nil
    :fetch_leaf  | nil
    :blocking    | nil
  end

  test "#{label} is the store's Error, with the hint" do
    Given
    executor = RecordingGraphqlExecutor.new([[out, err, false]])

    Expect
    assert_raises(Store::Error) { Store.new(executor: executor).fetch(ref("plans#1")) }.message.include?(hint)

    Where
    label                       | out                                                        | err                                | hint
    "a missing gh"              | ""                                                         | "No such file or directory - gh"   | "brew install gh"
    "an unauthenticated gh"     | ""                                                         | "To get started, run: gh auth login" | "gh auth login"
    "any other gh failure"      | JSON.generate("errors" => [{ "type" => "SERVICE_UNAVAILABLE", "message" => "slow down" }]) | "" | "slow down"
    "a non-JSON answer"         | "<html>" | "502" | "502"
  end

  test "#{label} is the store's RateLimitedError, with the reset gh's rate_limit resource names (dev#1222)" do
    Given "a refused query, then the REST rate_limit answer"
    executor = RecordingGraphqlExecutor.new([[out, err, false], [JSON.generate("resources" => { "graphql" => { "reset" => 1_798_545_569 } }), "", true]])

    When
    error = assert_raises(Dev::Plan::Store::RateLimitedError) { Store.new(executor: executor).fetch(ref("plans#1")) }

    Then "the reset is the resource's instant; the message is gh's; the second call was the REST read"
    error.resets_at == Time.at(1_798_545_569).utc
    error.message == message
    executor.calls.fetch(1).fetch(:argv) == ["gh", "api", "rate_limit"]

    Where
    label                            | out                                                                       | err                                                  | message
    "gh's stderr saying so"          | ""                                                                        | "gh: API rate limit exceeded for user ID 2636122."   | "gh: API rate limit exceeded for user ID 2636122."
    "a RATE_LIMITED GraphQL error"   | JSON.generate("errors" => [{ "type" => "RATE_LIMITED", "message" => "API rate limit exceeded" }]) | "" | "API rate limit exceeded"
  end

  test "a rate limit whose reset cannot be read — #{label} — is one minute from now (dev#1222)" do
    Given "a refused query, and a REST read that answers nothing usable"
    executor = RecordingGraphqlExecutor.new([["", "gh: API rate limit exceeded for user ID 1.", false], rest])
    before = Time.now

    When
    error = assert_raises(Dev::Plan::Store::RateLimitedError) { Store.new(executor: executor).fetch(ref("plans#1")) }

    Then
    (error.resets_at - before).between?(Store::RATE_LIMIT_FALLBACK, Store::RATE_LIMIT_FALLBACK + 5)

    Where
    label                    | rest
    "the REST read refused"  | ["", "gh: API rate limit exceeded", false]
    "a non-JSON answer"      | ["<html>", "", true]
    "no reset in the answer" | [JSON.generate("resources" => {}), "", true]
  end

  PLAN_ONE = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 1)

  test "a response of an unexpected shape (#{label}) is the store's Error naming the surprise" do
    Given
    executor = RecordingGraphqlExecutor.new([[JSON.generate(body), "", true]])

    Expect
    assert_raises(Store::Error) { read.call(Store.new(executor: executor)) }.message.start_with?("unexpected gh api response")

    Where
    label                          | body                                                        | read
    "no data object"               | { "errors" => [] }                                          | ->(store) { store.fetch(PLAN_ONE) }
    "an issue without subIssues"   | { "data" => { "rateLimit" => PLAN_RATE_LIMIT, "repository" => { "issue" => { "number" => 1 } } } } | ->(store) { store.fetch(PLAN_ONE) }
    "a leaf without its fields"    | { "data" => { "rateLimit" => LEAF_RATE_LIMIT, "repository" => { "issue" => { "number" => 1 } } } } | ->(store) { store.fetch_leaf(PLAN_ONE) }
    "an issue without blocking"    | { "data" => { "rateLimit" => LEAF_RATE_LIMIT, "repository" => { "issue" => { "number" => 1 } } } } | ->(store) { store.blocking(PLAN_ONE) }
    "issues without nodes"         | { "data" => { "rateLimit" => OPEN_PLANS_RATE_LIMIT, "repository" => { "issues" => {} } } } | ->(store) { store.open_plans("d3mlabs/plans") }
    "an answer without rateLimit"  | { "data" => { "repository" => { "issue" => { "number" => 1 } } } } | ->(store) { store.fetch(PLAN_ONE) }
    "a rateLimit without a reset"  | { "data" => { "rateLimit" => { "cost" => 4, "remaining" => 4547 }, "repository" => { "issue" => { "number" => 1 } } } } | ->(store) { store.fetch(PLAN_ONE) }
    "a rateLimit whose reset is no instant" | { "data" => { "rateLimit" => { "cost" => 4, "remaining" => 4547, "resetAt" => "soon" }, "repository" => { "issue" => { "number" => 1 } } } } | ->(store) { store.fetch(PLAN_ONE) }
  end

  # plans#136's tripwire: a sized connection without its `pageInfo` would
  # read short and derive wrong, so a page without one — or an overflow
  # without a cursor to read on from — is a surprise, never one page.
  test "a sized page of an unexpected shape (#{label}) is the store's Error, never a plan read short" do
    Given "the answers, built by the test over its own helpers"
    executor = RecordingGraphqlExecutor.new(responses.call(self))

    Expect
    assert_raises(Store::Error) { read.call(Store.new(executor: executor)) }.message.start_with?("unexpected gh api response for d3mlabs/plans#1")

    Where
    label                                  | responses | read
    "a sub-issue page without pageInfo"    | ->(t) { [t.issue_response(t.issue_json(1, "subIssues" => { "nodes" => [] }))] } | ->(store) { store.fetch(PLAN_ONE) }
    "a PR page without pageInfo"           | ->(t) { [t.issue_response(t.issue_json(1, "closedByPullRequestsReferences" => { "nodes" => [] }))] } | ->(store) { store.fetch_leaf(PLAN_ONE) }
    "a blocker page without pageInfo"      | ->(t) { [t.issue_response(t.issue_json(1, "blockedBy" => { "nodes" => [] }))] } | ->(store) { store.fetch_leaf(PLAN_ONE) }
    "a PR's label page without pageInfo"   | ->(t) { [t.issue_response(t.issue_json(1, "closedByPullRequestsReferences" => t.connection([t.pr_json(2, head: "ai/1-x").merge("labels" => { "nodes" => [] })])))] } | ->(store) { store.fetch_leaf(PLAN_ONE) }
    "an overflowing page without a cursor" | ->(t) { [t.issue_response(t.issue_json(1, "subIssues" => { "pageInfo" => { "hasNextPage" => true, "endCursor" => nil }, "nodes" => [] }))] } | ->(store) { store.fetch(PLAN_ONE) }
    "a follow page of another shape"       | ->(t) { [t.plan_response(t.issue_json(1), [], next_cursor: "Mg"), [JSON.generate("data" => { "rateLimit" => PLAN_RATE_LIMIT, "repository" => { "issue" => nil } }), "", true]] } | ->(store) { store.fetch(PLAN_ONE) }
  end

  # plans#136: every query's own `rateLimit` answer is the meter — the REST
  # resource lags it by minutes — summed over a pass, the latest remaining
  # and reset kept, and cleared at the next pass's start.
  test "the meter sums a pass's costs over several reads and keeps the latest remaining and reset; reset starts the next pass at zero" do
    Given "a meter shared with the store, and the answers of one pass — an open-plans page, a plan, a leaf — and of the next"
    meter = Dev::Plan::ReadMeter.new
    executor = RecordingGraphqlExecutor.new([
      open_plans_response([[1, nil]], nil),
      plan_response(issue_json(1), [], rate_limit: SUB_ISSUES_PAGE_RATE_LIMIT),
      issue_response(issue_json(2)),
      plan_response(issue_json(1), []),
    ])
    store = Store.new(executor: executor, meter: meter)
    before = meter.budget

    When "one pass reads three times; the meter is reset; the next pass reads once"
    store.open_plans("d3mlabs/plans")
    store.fetch(ref("plans#1"))
    store.fetch_leaf(ref("plans#2"))
    first_pass = meter.budget
    meter.reset
    cleared = meter.budget
    store.fetch(ref("plans#1"))
    second_pass = meter.budget

    Then "nothing before a read; the first pass's cost is the sum, its remaining and reset the last answer's; the reset clears the sum alone"
    before.nil?
    first_pass == Dev::Plan::ReadMeter::Budget.new(cost: 1 + PLAN_COST + LEAF_COST, remaining: 3255, resets_at: Time.utc(2026, 12, 29, 13, 12, 34))
    cleared == Dev::Plan::ReadMeter::Budget.new(cost: 0, remaining: 3255, resets_at: Time.utc(2026, 12, 29, 13, 12, 34))
    second_pass == Dev::Plan::ReadMeter::Budget.new(cost: PLAN_COST, remaining: 3256, resets_at: Time.utc(2026, 12, 29, 13, 12, 34))
    executor.calls.all? { |call| request(call)["query"].include?("rateLimit { cost remaining resetAt }") }
  end

  test "a rate limit met after an answer has been seen takes its reset from that answer; the REST resource is never asked (plans#136)" do
    Given "a plan read, then a refused one"
    executor = RecordingGraphqlExecutor.new([
      plan_response(issue_json(1), [], rate_limit: SUB_ISSUES_PAGE_RATE_LIMIT),
      ["", "gh: API rate limit exceeded for user ID 2636122.", false],
    ])
    store = Store.new(executor: executor)
    store.fetch(ref("plans#1"))

    When
    error = assert_raises(Dev::Plan::Store::RateLimitedError) { store.fetch(ref("plans#1")) }

    Then
    error.resets_at == Time.utc(2026, 12, 29, 13, 29, 36)
    executor.calls.size == 2
    executor.calls.none? { |call| call[:argv] == ["gh", "api", "rate_limit"] }
  end

  test "open_plans pages through the repo's open issues and keeps the parentless ones; every page asks rateLimit" do
    Given
    executor = RecordingGraphqlExecutor.new([open_plans_response([[1, nil], [2, 1]], "c1"), open_plans_response([[3, nil]], nil)])

    When
    roots = Store.new(executor: executor).open_plans("d3mlabs/plans")

    Then
    roots == [ref("plans#1"), ref("plans#3")]
    executor.calls.map { |call| request(call)["variables"]["after"] } == [nil, "c1"]
    executor.calls.all? { |call| request(call)["query"].include?("rateLimit { cost remaining resetAt }") }
  end
end
