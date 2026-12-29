# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "pathname"
require "stringio"
require "support/fake_node_checkout"
require "support/fake_plan_issues"
require "support/recording_ui"
require "tmpdir"

# The comments and labels `apply-workflows` reads and writes, by
# `owner/repo#n` — a PR's under its own number; the slice the verb
# touches, over the whole-port fake.
class ApplyWorkflowsIssues < FakePlanIssues
  attr_reader :writes

  # @param label_stuck [Boolean] whether a removal leaves the label on, as
  #   a write GitHub swallowed would
  def initialize(label_stuck: false)
    super()
    @comments = Hash.new { |hash, key| hash[key] = [] }
    @label_sets = Hash.new { |hash, key| hash[key] = [] }
    @writes = []
    @label_stuck = label_stuck
    @next_id = 0
  end

  # A comment as posted, its id growing GitHub-wide.
  def seed_comment(ref, body)
    @next_id += 1
    @comments[ref.to_s] << Dev::Plan::Issues::Comment.new(
      id: @next_id, url: "https://github.com/#{ref.owner_repo}/issues/#{ref.number}#issuecomment-#{@next_id}", body: body,
    )
  end

  def seed_label(ref, name)
    @label_sets[ref.to_s] << name
  end

  def comments(ref)
    @comments[ref.to_s].dup
  end

  def labels(ref)
    @label_sets[ref.to_s].dup
  end

  def remove_label(ref, name)
    @writes << [:remove_label, ref.to_s, name]
    @label_sets[ref.to_s] -= [name] unless @label_stuck
    labels(ref)
  end

  def viewer_login
    "operator"
  end
end

# The PR side: what `fetch` answers for a PR's page.
class ApplyWorkflowsPullRequests
  def initialize(details)
    @details = details
  end

  def fetch(url)
    @details.fetch(url)
  end
end

# A settings stand-in: the org for a bare `repo#n`, nothing else read.
class ApplyWorkflowsSettings
  def default_org
    "d3mlabs"
  end
end

# The workspace's one fact the verb reads — the repo a bare `n` is read
# against — named, since the fixture's origin is a bare repo on disk,
# not a GitHub URL.
class ApplyWorkflowsWorkspace < Dev::Plan::Workspace
  def initialize(project_root:, origin_repo:)
    super(project_root: project_root)
    @origin_repo = origin_repo
  end

  def origin_repo
    @origin_repo
  end
end

# No host hygiene under test.
class ApplyWorkflowsHostService < Dev::HostService
  def initialize; end
  def sync_skills(project_root: nil); end
  def sync_learnings(project_root: nil); end
end

# `dev plan apply-workflows` (dev#1181): the patch read off the comments,
# applied in a throwaway worktree on the PR's head, committed as the
# operator, pushed, the label lifted — and each refusal. The checkout is
# `FakeNodeCheckout` over a plain directory (dev#1271), its refusals
# declared; the one end-to-end apply and push keeps the real `fixture`:
# a bare origin and a clone.
transform!(RSpock::AST::Transformation)
class Dev::Plan::ApplyWorkflowsTest < Minitest::Test
  REPO = "d3mlabs/demo"
  HEAD = "ai/12-thing"
  PR_URL = "https://github.com/d3mlabs/demo/pull/41"
  WORKFLOW = ".github/workflows/ci.yml"
  BRANCH = "dev-plan/apply-workflows/41"
  # A workflow patch as a pass withholds one: the workflow added whole.
  PATCH = Dev::Plan::WorkflowsPatch.new(
    diff: "diff --git a/#{WORKFLOW} b/#{WORKFLOW}\nnew file mode 100644\n--- /dev/null\n+++ b/#{WORKFLOW}\n@@ -0,0 +1 @@\n+on: push\n",
  )

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

  def detail(merged: false, body: stamped_body)
    Dev::Plan::GithubPullRequests::Detail.new(number: 41, html_url: PR_URL, head: HEAD, title: "Thing", body: body, merged: merged)
  end

  # The PR body a pass leaves: dev's stamp names the node.
  def stamped_body
    "Implements it.\n\nCloses #{REPO}#12\n\n<!-- dev:build-node #{REPO}#12 base:abc model:none parent-synced-at:none -->\n"
  end

  # The built comment a pass leaves with the patch under its marker.
  def marked_comment(patch)
    "> ✅ Built – on operator's machine · dispatch x\n> #{PR_URL}\n\n#{patch.section}"
  end

  # A bare origin with `main` and the PR's head on it, the operator's
  # clone with a git identity of their own, and a workflow patch made the
  # way a pass makes one — staged, diffed with `--binary`, unstaged.
  def fixture
    dir = Pathname(Dir.mktmpdir("apply-workflows-"))
    seed = dir / "seed"
    seed.mkpath
    git(seed, "init", "-q", "-b", "main")
    (seed / "README.md").write("readme\n")
    git(seed, "add", "-A")
    git(seed, "commit", "-q", "-m", "one")
    origin = dir / "origin.git"
    system("git", "init", "-q", "--bare", "-b", "main", origin.to_s, exception: true)
    git(seed, "push", "-q", origin.to_s, "main")
    git(seed, "checkout", "-q", "-b", HEAD)
    (seed / "thing.txt").write("thing\n")
    git(seed, "add", "-A")
    git(seed, "commit", "-q", "-m", "the pass's commit")
    git(seed, "push", "-q", origin.to_s, HEAD)
    (seed / WORKFLOW).dirname.mkpath
    (seed / WORKFLOW).write("on: push\n")
    git(seed, "add", "-A")
    patch = Dev::Plan::WorkflowsPatch.new(diff: Dev::Lifecycle::Git.new(root: seed).capture(["diff", "--cached", "--binary", "--", ".github/workflows"]))
    clone = dir / "clone"
    system("git", "clone", "-q", origin.to_s, clone.to_s, exception: true)
    git(clone, "config", "user.name", "Operator")
    git(clone, "config", "user.email", "operator@example.com")
    [dir, origin, clone, patch]
  end

  # The fake checkout over a plain directory under a temp dir: origin
  # holds `main` and the PR's head, one file ahead of it. The fake's
  # refusals pass through.
  def fake_fixture(**refusals)
    dir = Pathname(Dir.mktmpdir("apply-workflows-"))
    root = dir / "clone"
    root.mkpath
    files = { "main" => { "README.md" => "readme\n" }, HEAD => { "thing.txt" => "thing\n" } }
    [dir, FakeNodeCheckout.new(root: root, origin_branches: ["main", HEAD], files: files, **refusals)]
  end

  # The checkout's identity and the search root are named here: the
  # checkout at `root` is `origin_repo`'s, and nothing lives under the
  # search root. `node_checkouts` answers the adapter over a located
  # checkout: the real one by default, the fake's own for a fake.
  def accessor(root, issues:, pull_requests:, ui: RecordingUi.new, origin_repo: REPO, node_checkouts: Dev::Plan::Accessor::DEFAULT_NODE_CHECKOUTS)
    Dev::Plan::Accessor.new(
      project_root: root, ui: ui, issues: issues, pull_requests: pull_requests, settings: ApplyWorkflowsSettings.new,
      host_service: ApplyWorkflowsHostService.new, workspace: ApplyWorkflowsWorkspace.new(project_root: root, origin_repo: origin_repo),
      checkouts: Dev::Plan::Checkouts.new(project_root: root, origin_repo: origin_repo, search_root: root.dirname / "src"),
      node_checkouts: node_checkouts,
    )
  end

  # The accessor over a fake checkout: the located path is the fake's root, so the fake answers.
  def fake_accessor(checkout, issues:, pull_requests:, ui: RecordingUi.new, origin_repo: REPO)
    accessor(checkout.root, issues: issues, pull_requests: pull_requests, ui: ui, origin_repo: origin_repo, node_checkouts: ->(_root) { checkout })
  end

  def worktree_of(root)
    root / ".git" / "dev" / "worktrees" / "41"
  end

  def notes(ui)
    ui.events.select { |event| event.kind == :note }.map(&:text)
  end

  # The worktree a refusal names, as the path it stands at.
  def kept_worktree(error)
    Pathname(error.message[/worktree kept at (?<path>\S+):/, :path]).realpath
  end

  test "the patch under the pass's comment marker is applied on the PR's head, committed as the operator, pushed, and the label lifted; the newest patch comment wins; the worktree and its branch are gone" do
    Given "the node's comments: an older pass's patch, then the one that counts"
    dir, origin, clone, patch = fixture
    issues = ApplyWorkflowsIssues.new
    issues.seed_comment(ref("#12"), marked_comment(Dev::Plan::WorkflowsPatch.new(diff: "diff --git a/.github/workflows/old.yml b/.github/workflows/old.yml\n")))
    issues.seed_comment(ref("#12"), marked_comment(patch))
    issues.seed_label(ref("#41"), "workflows-patch")
    ui = RecordingUi.new
    before = git(clone, "rev-parse", "HEAD")

    When
    accessor(clone, issues: issues, pull_requests: ApplyWorkflowsPullRequests.new(PR_URL => detail), ui: ui).apply_workflows("41")

    Then "origin's head carries the workflow on top of the pass's commit, by the operator"
    git(origin, "ls-tree", "-r", "--name-only", HEAD).lines.map(&:strip).sort == [WORKFLOW, "README.md", "thing.txt"]
    git(origin, "log", "--format=%an|%s", HEAD).lines.map(&:strip) == ["Operator|Apply the pass's workflow changes", "Operator|the pass's commit", "Operator|one"]
    git(origin, "show", "#{HEAD}:#{WORKFLOW}") == "on: push"
    issues.writes == [[:remove_label, "#{REPO}#41", "workflows-patch"]]
    issues.labels(ref("#41")) == []
    !worktree_of(clone).exist?
    git(clone, "worktree", "list").lines.size == 1
    git(clone, "branch", "--list", "dev-plan/apply-workflows/41") == ""
    git(clone, "rev-parse", "HEAD") == before
    notes(ui).last == "{{v}} pushed the workflow patch onto #{HEAD} — #{PR_URL}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a PR named by its URL whose body carries ai-flow's marker and whose own comment holds ai-flow's `the patch` block applies the same way, with no label to lift" do
    Given
    dir, checkout = fake_fixture
    issues = ApplyWorkflowsIssues.new
    issues.seed_comment(ref("#41"), "✅ **/build** — committed abc.\n\n<details><summary>the patch</summary>\n\n```diff\n#{PATCH.diff}```\n\n</details>")
    body = "Closes #12\n\n<!-- ai-flow:build #12 base:abc -->\n"

    When
    fake_accessor(checkout, issues: issues, pull_requests: ApplyWorkflowsPullRequests.new(PR_URL => detail(body: body))).apply_workflows(PR_URL)

    Then "the patch applied on a worktree stood on the head, committed as the operator, pushed onto the head; the worktree gone"
    checkout.prepared.map(&:to_a) == [[41, BRANCH, [HEAD], HEAD]]
    worktree = checkout.worktrees.fetch(0)
    worktree.applied == [PATCH.diff]
    worktree.commits.map { |commit| [commit.message, commit.identity, commit.files] } == [["Apply the pass's workflow changes", {}, [WORKFLOW]]]
    worktree.pushes == [HEAD]
    checkout.removed == [BRANCH]
    !worktree_of(checkout.root).exist?
    issues.writes == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "--dry prints the files the patch touches and the patch, and changes nothing" do
    Given
    dir, checkout = fake_fixture
    issues = ApplyWorkflowsIssues.new
    issues.seed_comment(ref("#12"), marked_comment(PATCH))
    issues.seed_label(ref("#41"), "workflows-patch")
    ui = RecordingUi.new

    When
    fake_accessor(checkout, issues: issues, pull_requests: ApplyWorkflowsPullRequests.new(PR_URL => detail), ui: ui).apply_workflows("#{REPO}#41", dry: true)

    Then
    notes(ui).last == "would apply the patch onto #{HEAD} and push it as you — touches #{WORKFLOW}:"
    ui.events.select { |event| event.kind == :echo }.map(&:text) == PATCH.diff.lines(chomp: true)
    checkout.prepared.empty?
    issues.labels(ref("#41")) == ["workflows-patch"]
    !worktree_of(checkout.root).exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a merged PR is refused before anything is read: its head is gone from under the patch" do
    Given
    dir, checkout = fake_fixture
    issues = ApplyWorkflowsIssues.new
    issues.seed_comment(ref("#12"), marked_comment(PATCH))

    When
    error = assert_raises(Dev::Plan::Accessor::PullRequestMergedError) do
      fake_accessor(checkout, issues: issues, pull_requests: ApplyWorkflowsPullRequests.new(PR_URL => detail(merged: true))).apply_workflows("41")
    end

    Then
    error.message == "#{PR_URL} is merged — its head is gone from under the patch; open the workflow change as a PR of its own"
    checkout.prepared.empty?
    !worktree_of(checkout.root).exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "no comment carrying a patch — on the PR or its node — is the typed refusal naming both" do
    Given
    dir, checkout = fake_fixture
    issues = ApplyWorkflowsIssues.new
    issues.seed_comment(ref("#12"), "> ✅ Built\n> #{PR_URL}")

    When
    error = assert_raises(Dev::Plan::Accessor::NoWorkflowsPatchError) do
      fake_accessor(checkout, issues: issues, pull_requests: ApplyWorkflowsPullRequests.new(PR_URL => detail)).apply_workflows("41")
    end

    Then
    error.message == "no workflow patch in the comments of #{REPO}#41 or #{REPO}#12 — none was withheld, or it was applied already"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a patch that does not apply on the head is refused naming the worktree, which is kept on the head" do
    Given "a checkout whose git rejects the patch — the head grew the workflow since the pass, with other content"
    dir, checkout = fake_fixture(reject_patch: "error: patch failed: #{WORKFLOW}:1")
    issues = ApplyWorkflowsIssues.new
    issues.seed_comment(ref("#12"), marked_comment(PATCH))

    When
    error = assert_raises(Dev::Plan::Accessor::PatchRejectedError) do
      fake_accessor(checkout, issues: issues, pull_requests: ApplyWorkflowsPullRequests.new(PR_URL => detail)).apply_workflows("41")
    end

    Then
    error.message.start_with?("the patch does not apply on #{HEAD} — worktree kept at ")
    error.message.include?(": git apply --index - failed")
    error.message.include?("error: patch failed: #{WORKFLOW}:1")
    kept_worktree(error) == worktree_of(checkout.root).realpath
    checkout.prepared.map(&:to_a) == [[41, BRANCH, [HEAD], HEAD]]
    (worktree_of(checkout.root) / "thing.txt").exist?
    checkout.worktrees.fetch(0).commits.empty?
    checkout.removed.empty?
    issues.writes == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a push the remote refuses is the typed refusal naming the worktree; the label stays" do
    Given "an origin that refuses every push"
    dir, checkout = fake_fixture(refuse_push: "no pushes today")
    issues = ApplyWorkflowsIssues.new
    issues.seed_comment(ref("#12"), marked_comment(PATCH))
    issues.seed_label(ref("#41"), "workflows-patch")

    When
    error = assert_raises(Dev::Plan::Accessor::PushRefusedError) do
      fake_accessor(checkout, issues: issues, pull_requests: ApplyWorkflowsPullRequests.new(PR_URL => detail)).apply_workflows("41")
    end

    Then "the commit is in the kept worktree, unpushed"
    error.message.start_with?("the push onto #{HEAD} was refused — worktree kept at ")
    kept_worktree(error) == worktree_of(checkout.root).realpath
    error.message.include?("no pushes today")
    checkout.worktrees.fetch(0).commits.size == 1
    checkout.worktrees.fetch(0).pushes.empty?
    checkout.removed.empty?
    issues.labels(ref("#41")) == ["workflows-patch"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "this machine without a checkout of the PR's repo is the typed refusal naming `dev clone`" do
    Given "a checkout of another repo, and an empty search root"
    dir, checkout = fake_fixture
    issues = ApplyWorkflowsIssues.new
    issues.seed_comment(ref("#12"), marked_comment(PATCH))

    When
    error = assert_raises(Dev::Plan::Accessor::NoCheckoutError) do
      fake_accessor(checkout, issues: issues, pull_requests: ApplyWorkflowsPullRequests.new(PR_URL => detail), origin_repo: "d3mlabs/other").apply_workflows("#{REPO}#41")
    end

    Then
    error.message == "this machine has no checkout of #{REPO} — `dev clone #{REPO}` first"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the checkouts default reads this machine's search root, so it goes through the guard; lifted, it reads `$DEV_CD_ROOT`" do
    Given "an accessor without `checkouts:`, over a checkout of another repo"
    dir, checkout = fake_fixture
    issues = ApplyWorkflowsIssues.new
    issues.seed_comment(ref("#12"), marked_comment(PATCH))
    pull_requests = ApplyWorkflowsPullRequests.new(PR_URL => detail)
    defaults = Dev::Plan::Accessor.new(
      project_root: checkout.root, ui: RecordingUi.new, issues: issues, pull_requests: pull_requests, settings: ApplyWorkflowsSettings.new,
      host_service: ApplyWorkflowsHostService.new, workspace: ApplyWorkflowsWorkspace.new(project_root: checkout.root, origin_repo: "d3mlabs/other"),
    )
    previous_root = ENV.fetch("DEV_CD_ROOT", nil)

    When "guarded, then lifted with an empty search root on the environment"
    probed = assert_raises(Dev::HostProbeGuard::ProbedError) { defaults.apply_workflows("#{REPO}#41") }
    guard = allow_host_probes
    ENV["DEV_CD_ROOT"] = (dir / "src").to_s
    no_checkout = assert_raises(Dev::Plan::Accessor::NoCheckoutError) { defaults.apply_workflows("#{REPO}#41") }

    Then
    probed.message.include?("checkouts:")
    no_checkout.message == "this machine has no checkout of #{REPO} — `dev clone #{REPO}` first"

    Cleanup
    if previous_root.nil?
      ENV.delete("DEV_CD_ROOT")
    else
      ENV["DEV_CD_ROOT"] = previous_root
    end
    restore_host_probe_guard(guard)
    FileUtils.rm_rf(dir)
  end

  test "a label still on the PR after the removal is the typed error; the push happened" do
    Given
    dir, checkout = fake_fixture
    issues = ApplyWorkflowsIssues.new(label_stuck: true)
    issues.seed_comment(ref("#12"), marked_comment(PATCH))
    issues.seed_label(ref("#41"), "workflows-patch")

    When
    error = assert_raises(Dev::Plan::Accessor::LabelError) do
      fake_accessor(checkout, issues: issues, pull_requests: ApplyWorkflowsPullRequests.new(PR_URL => detail)).apply_workflows("41")
    end

    Then
    error.message == "#{REPO}#41 still carries `workflows-patch` after the write"
    checkout.worktrees.fetch(0).pushes == [HEAD]
    checkout.removed == [BRANCH]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a malformed ref is the usage error" do
    Given
    dir, checkout = fake_fixture

    When
    error = assert_raises(Dev::Plan::Accessor::UsageError) do
      fake_accessor(checkout, issues: ApplyWorkflowsIssues.new, pull_requests: ApplyWorkflowsPullRequests.new({})).apply_workflows("nope")
    end

    Then
    error.message.start_with?("\"nope\" is not an issue reference")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  def git(root, *args)
    Dev::Lifecycle::Git.new(root: root).capture(args, env: { "GIT_AUTHOR_NAME" => "Operator", "GIT_AUTHOR_EMAIL" => "operator@example.com",
                                                             "GIT_COMMITTER_NAME" => "Operator", "GIT_COMMITTER_EMAIL" => "operator@example.com" }).strip
  end
end
