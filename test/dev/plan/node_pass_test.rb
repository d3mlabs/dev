# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/build_container"
require "dev/footprint"
require "dev/plan"
require "fileutils"
require "pathname"
require "stringio"
require "support/fake_container_engine"
require "support/fake_plan_issues"
require "support/fake_plan_store"
require "support/plan_pull_requests"
require "support/recording_ui"
require "support/sorbet_helper"
require "tmpdir"

# The GitHub writes a node's pass makes, recorded in order, and the
# node's comments as they read after them; the reads it needs answered
# from a table. The slice the pass touches, over the whole-port fake.
class RecordingNodeIssues < FakePlanIssues
  attr_reader :writes

  # @param comments_allowed [Integer, nil] how many comments succeed before
  #   GitHub refuses them; nil for all
  # @param editable [Boolean] whether an edit finds its comment; false
  #   answers every edit as GitHub answers one for a deleted comment
  # @param labels_stick [Array<String>] the issues and PRs (`owner/repo#n`)
  #   whose label writes change nothing, as ones GitHub swallowed would:
  #   the readback is the verdict
  def initialize(permissions: {}, default_branch: "main", viewer: "operator", comments_allowed: nil, editable: true, labels_stick: [])
    super()
    @permissions = permissions
    @default_branch = default_branch
    @viewer = viewer
    @comments_allowed = comments_allowed
    @editable = editable
    @labels_stick = labels_stick
    @writes = []
    @bodies = {}
    @label_sets = {}
  end

  def comment(ref, body)
    raise Dev::Plan::Issues::Error, "HTTP 403" if @comments_allowed && @bodies.size >= @comments_allowed

    @writes << [:comment, ref.to_s, body]
    id = @bodies.size + 1
    @bodies[id] = body
    Dev::Plan::Issues::Comment.new(id: id, url: "https://github.com/#{ref.owner_repo}/issues/#{ref.number}#issuecomment-#{id}", body: body)
  end

  # Labels as GitHub holds them, by `owner/repo#n` — a PR's under its own number.
  def labels(ref)
    @label_sets.fetch(ref.to_s, []).dup
  end

  def add_labels(ref, names)
    @writes << [:add_labels, ref.to_s, names]
    @label_sets[ref.to_s] = (labels(ref) + names).uniq unless @labels_stick.include?(ref.to_s)
    labels(ref)
  end

  def remove_label(ref, name)
    raise Dev::Plan::Issues::Error, "gh api repos/#{ref.owner_repo}/issues/#{ref.number}/labels/#{name} failed: HTTP 404" unless labels(ref).include?(name)

    @writes << [:remove_label, ref.to_s, name]
    @label_sets[ref.to_s] = labels(ref) - [name] unless @labels_stick.include?(ref.to_s)
    labels(ref)
  end

  # A label as set before the pass (a previous pass's `workflows-patch`).
  def seed_label(ref, name)
    @label_sets[ref.to_s] = (labels(ref) + [name]).uniq
  end

  def edit_comment(ref, id, body)
    unless @editable && @bodies.key?(id)
      raise Dev::Plan::Issues::Error, "gh api repos/#{ref.owner_repo}/issues/comments/#{id} failed: HTTP 404: Not Found"
    end

    @writes << [:edit_comment, ref.to_s, id, body]
    @bodies[id] = body
  end

  def close_completed(ref)
    @writes << [:close_completed, ref.to_s]
  end

  def collaborator_permission(owner_repo, login)
    @permissions.fetch([login, owner_repo], "read")
  end

  def default_branch(_owner_repo)
    @default_branch
  end

  def viewer_login
    @viewer
  end

  # The node's comments as they read now: each one posted, in order, with
  # the body its last edit left.
  def comment_bodies
    @bodies.values
  end

  # The body the start comment was posted with, before any edit.
  def start_comment
    @writes.fetch(0).fetch(2)
  end
end

# The PR side: what the pass opened or refreshed, and the blockers' PRs
# the brief reads; every PR fetched targets `base`.
class RecordingNodePullRequests
  attr_reader :writes

  def initialize(open: {}, refuse_review: false, base: "main")
    @open = open
    @refuse_review = refuse_review
    @base = base
    @writes = []
    @next_number = 40
  end

  def find_open(owner_repo, head:)
    number = @open[head]
    number && detail(owner_repo, number, head)
  end

  def open(owner_repo, head:, base:, title:, body:)
    @next_number += 1
    @writes << [:open, head, base, title, body]
    detail(owner_repo, @next_number, head)
  end

  def update_body(_owner_repo, number, body:)
    @writes << [:update_body, number, body]
  end

  def request_reviewers(_owner_repo, number, logins:)
    raise Dev::Plan::GithubPullRequests::Error, "HTTP 422: Review cannot be requested from pull request author." if @refuse_review

    @writes << [:request_reviewers, number, logins]
  end

  def fetch(url)
    detail("d3mlabs/demo", Integer(url.split("/").last), "ai/x", body: "Summary of #{url}")
  end

  def diff(url)
    "diff of #{url}\n"
  end

  private

  def detail(owner_repo, number, head, body: "")
    Dev::Plan::GithubPullRequests::Detail.new(
      number: number, html_url: "https://github.com/#{owner_repo}/pull/#{number}", head: head, base: @base, title: "PR", body: body, merged: false,
    )
  end
end

# An agent whose pass is a script over the tree it is handed: what it
# writes there, what it says, how its turn ends — recording the prompt
# and the model rungs it was handed.
class ScriptedAgent < Dev::Agent::Accessor
  attr_reader :calls
  attr_writer :during

  # @param write [Hash{String => String}, Array<Hash{String => String}>] the
  #   files the agent writes under the tree, by relative path — every
  #   turn, or one hash per turn in order (a rework's two turns)
  # @param during [Proc, nil] what happens elsewhere while the agent
  #   works — a base's PR merging, say
  def initialize(write: {}, text: "Done.", stop: "end_turn", model: "acme-large-v2", usage: nil, during: nil)
    super()
    @write = write
    @text = text
    @stop = stop
    @model = model
    @usage = usage
    @during = during
    @calls = []
  end

  def run_prompt(prompt, cwd:, model: nil, force: false, json: false, resume: nil, caller_model: nil, verb: RUN_VERB, out: $stdout, err: $stderr)
    @calls << { prompt: prompt, cwd: cwd, model: model, force: force, caller_model: caller_model, verb: verb }
    @during&.call
    writes = @write.is_a?(Array) ? @write.fetch(@calls.size - 1, {}) : @write
    writes.each do |path, content|
      file = Pathname(cwd) / path
      file.dirname.mkpath
      file.write(content)
    end
    Dev::Agent::RunResult.new(session_id: "s", stop_reason: @stop, text: @text, model: @model, resumes: [], usage: @usage)
  end
end

# NodeCheckout as a pass sees it, with no repository beneath: the node's
# worktree path is a directory under the test's dir, which `prepare` and
# `prepare_rework` make — replacing one a previous pass left — and
# `remove` deletes, or refuses as git does a locked tree. Both answer the
# worktree the test stood for the number and record what they were
# asked. `head_of` answers the head the test gave the branch — dev's
# unless told — or refuses a branch gone from origin. A checkout that is
# no repository refuses every question as git does.
class StandingCheckout < Dev::Plan::NodeCheckout
  DEV_HEAD = Dev::Plan::NodeCheckout::Head.new(sha: "0ddba11000000000000000000000000000000000", author_name: "dev", author_email: "dev@d3mlabs")

  attr_reader :prepared, :reworked, :removed, :heads_read

  # @param worktrees [Pathname] where the node worktrees stand
  # @param standing [Hash{Integer => Dev::Plan::NodeWorktree}] the worktree `prepare` answers, by node number
  # @param head [Dev::Plan::NodeCheckout::Head, nil] what `head_of` answers; nil for a branch gone from origin
  def initialize(worktrees:, standing: {}, refuse_removal: false, repository: true, head: DEV_HEAD)
    @worktrees = worktrees
    @standing = standing
    @refuse_removal = refuse_removal
    @repository = repository
    @head = head
    @prepared = []
    @reworked = []
    @removed = []
    @heads_read = []
  end

  def head_of(branch:)
    @heads_read << branch
    raise Dev::Plan::NodeCheckout::BranchGoneError, "origin no longer has #{branch} — nothing to rework" if @head.nil?

    @head
  end

  def prepare_rework(number:, branch:, default_branch:)
    @reworked << { number: number, branch: branch, default_branch: default_branch }
    path = worktree_path(number)
    FileUtils.rm_rf(path)
    path.mkpath
    @standing.fetch(number)
  end

  def worktree_path(number)
    raise Dev::Lifecycle::Git::CommandFailedError, "git rev-parse --git-common-dir failed: fatal: not a git repository" unless @repository

    @worktrees / number.to_s
  end

  def prepare(number:, branch:, bases:, default_branch:)
    @prepared << { number: number, branch: branch, bases: bases, default_branch: default_branch }
    path = worktree_path(number)
    FileUtils.rm_rf(path)
    path.mkpath
    @standing.fetch(number)
  end

  def remove(worktree)
    raise Dev::Lifecycle::Git::CommandFailedError, "git worktree remove --force #{worktree.path} failed: fatal: '#{worktree.path}' is locked" if @refuse_removal

    @removed << worktree
    FileUtils.rm_rf(worktree.path)
  end
end

# The repository lock of a worktree or rebase with no repository beneath:
# keyed to a checkout nowhere, never held, since the doubles over it make
# no git move.
class NowhereLock < Dev::Plan::RepositoryLock
  def initialize
    super(locks: Dev::Plan::LockDir.new(dir: Pathname("/nowhere")), owner_repo: "d3mlabs/nowhere")
  end
end

# A rebase as a rework pass drives it (dev#1333), scripted: stopped on
# `conflicts` or applied when the worktree starts it; continued or
# aborted on the pass's word, each move logged. A `refusal` is what
# `continue!` raises, aborted first as the real one does.
class ScriptedRebase < Dev::Plan::Rebase
  BASE_HEAD = "feedface00000000feedface00000000feedface"

  def initialize(base:, log:, conflicts: [], refusal: nil)
    super(git: Dev::Lifecycle::Git.new(root: Pathname("/nowhere")), base: base, repository_lock: NowhereLock.new)
    @log = log
    @refusal = refusal
    @conflicts = conflicts
    @base_head = BASE_HEAD
    @in_progress = !conflicts.empty?
  end

  def continue!
    @log << :continue
    if @refusal
      abort!
      raise @refusal
    end
    @in_progress = false
  end

  def abort!
    @log << :abort
    @in_progress = false
  end
end

# The worktree of a rework pass, with no repository beneath: its path a
# directory under the test's dir, the base's sha the head the pass stood
# on, each git move logged in order. `stage_changes` answers the scripted
# `changes` in turn, false once they run out, and `staged?` what the last
# stage answered. `rebase` answers the scripted rebase, or raises what it
# was given. `strip_workflows` answers the scripted `carried` diff,
# `withhold_workflows` the scripted `withheld` one (dev#1339).
class ReworkWorktree < Dev::Plan::NodeWorktree
  attr_reader :log

  def initialize(path:, branch:, sha:, rebase:, log:, changes: [true], carried: nil, withheld: nil)
    base = Dev::Plan::NodeWorktree::Base.new(branch: "main", sha: sha, stacked: [], gone: [], default_branch: "main")
    super(git: Dev::Lifecycle::Git.new(root: path), branch: branch, base: base, repository_lock: NowhereLock.new)
    @rebase = rebase
    @log = log
    @changes = changes
    @carried = carried
    @withheld = withheld
    @staged = false
  end

  def ensure_clean!
    @log << :ensure_clean
  end

  def rebase(onto:)
    @log << [:rebase, onto]
    raise @rebase if @rebase.is_a?(StandardError)

    @rebase
  end

  def strip_workflows(since:)
    @log << [:strip, since]
    @carried
  end

  def stage_changes
    @log << :stage
    @staged = @changes.shift || false
  end

  def staged?
    @staged
  end

  def withhold_workflows
    @log << :withhold
    @withheld
  end

  def commit(message, allow_empty: false)
    @log << [:commit, message, allow_empty]
    "c0ffee"
  end

  def push(lease: nil)
    @log << [:push, lease]
  end
end

# A toolchain whose `dev up` and containers go quietly, the up logged in
# the worktree's order.
class LoggingToolchain < Dev::Plan::WorktreeToolchain
  def initialize(log:)
    @log = log
  end

  def install(worktree)
    @log << [:up, worktree]
    true
  end

  def uninstall(_worktree)
    []
  end
end

# Dev::Plan::NodePass over the fakes above, its checkout, worktree and
# toolchain as roles: the preflight refusals, the start comment, the
# worktree the pass works in, the agent pass, and the one terminal mark
# each outcome leaves. Three tests run the pass over a real checkout and
# a real `dev up`: the built outcome end to end, the operator's dirty
# clone left alone, two nodes of one repo at once.
transform!(RSpock::AST::Transformation)
class Dev::Plan::NodePassTest < Minitest::Test
  include SorbetHelper

  Base = Dev::Plan::NodeWorktree::Base
  REPO = "d3mlabs/demo"
  PLAN = "d3mlabs/demo#10"
  NODE = "d3mlabs/demo#12"
  BRANCH = "ai/12-second-thing"
  BLOCKER_BRANCH = "ai/11-first"
  BASE_SHA = "9f8e7d6c5b4a39281706f5e4d3c2b1a098765432"
  RUN = "https://github.com/d3mlabs/demo/actions/runs/777"
  PR_A = "https://github.com/d3mlabs/demo/pull/11"
  COMMIT_MESSAGE = "dev plan build-node: Second thing\n\nRequested by @JPDuchesne\nDriver @d3mlabs-buildhost"
  # The project file a repo declaring a Ruby carries: `dev up` converges it.
  DEV_YML = "name: demo\nruby: \"3.4.1\"\ncommands:\n  test:\n    run: ruby -e 'exit 0'\n"

  def setup
    @dir = Pathname(Dir.mktmpdir("node-pass-"))
    @worktrees = @dir / "worktrees"
    @ui = RecordingUi.new
    @err = StringIO.new
  end

  def teardown
    FileUtils.rm_rf(@dir)
    super
  end

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

  BLOCKER_PR = PlanPullRequests.pull_request(url: PR_A, head: BLOCKER_BRANCH)

  # A plan of three: #11 the node's blocker — built (open PR), done
  # (closed) or ready (nothing yet) — #12 the node waiting on it, #13 a
  # sibling.
  def store(node_labels: [], node_closure: nil, blocker: :built)
    FakePlanStore.new
      .add(PLAN, title: "The plan", author: "maintainer", updated_at: "2026-12-19T09:15:02Z",
        body: "# The plan\n\n### TL;DR\n\nShort.\n\n### Key decisions\n\n#### Decision: one\n\nYes.\n")
      .add("d3mlabs/demo#11", title: "First", parent: PLAN, author: "maintainer",
        pull_request: (BLOCKER_PR if blocker == :built), closure: (Dev::Plan::Closure::Completed if blocker == :done),
        body: FakePlanStore.templated_body(title: "First", provides: ["`first` — the first thing"]))
      .add(NODE, title: "Second thing", parent: PLAN, blocked_by: ["d3mlabs/demo#11"], labels: node_labels, closure: node_closure,
        body: "# Second thing\n\nModel: acme-mini\n\nDo the second thing.\n")
      .add("d3mlabs/demo#13", title: "Third", parent: PLAN)
  end

  DRIVER = Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost")
  REQUESTER = Dev::Plan::Requester.new(logins: ["JPDuchesne"])
  OPERATOR = Dev::Plan::Requester.new(logins: ["me"])

  def job(bases: [BLOCKER_BRANCH], run_url: RUN, summary_path: nil, model: nil, rework: false, requester: REQUESTER)
    Dev::Plan::NodeJob.new(
      plan: ref(PLAN), node: ref(NODE), bases: bases, requester: requester, driver: DRIVER, dispatch_id: "20261219T091502Z-7f3a", model: model,
      driver_run: "https://github.com/d3mlabs/demo/actions/runs/700", run_url: run_url, summary_path: summary_path, rework: rework,
    )
  end

  NODE_PR = "https://github.com/d3mlabs/demo/pull/41"
  REWORK_COMMIT_MESSAGE = "dev plan build-node --rework: Second thing\n\nRequested by @JPDuchesne\nDriver @d3mlabs-buildhost"
  # A head a person committed on the node's branch (dev#1339).
  TAKEN_HEAD = Dev::Plan::NodeCheckout::Head.new(sha: "5eaf00d000000000000000000000000000000000", author_name: "Jo", author_email: "jo@example.com")

  # The plan with the node built: its open PR on BRANCH, its blocker done.
  # The PR is ✋ mergeable and green unless its standing is named — a
  # test about what the rework runs names it (dev#1378).
  def rework_store(merged: false, mergeable: Dev::Plan::PullRequest::Mergeability::Mergeable, checks: Dev::Plan::PullRequest::Checks::Success)
    store(blocker: :done).add(
      NODE, title: "Second thing", parent: PLAN, blocked_by: ["d3mlabs/demo#11"], body: "# Second thing\n\nModel: acme-mini\n\nDo the second thing.\n",
      pull_request: PlanPullRequests.pull_request(url: NODE_PR, head: BRANCH, merged: merged, mergeable: mergeable, checks: checks),
    )
  end

  MERGEABLE = Dev::Plan::PullRequest::Mergeability::Mergeable
  CONFLICTING = Dev::Plan::PullRequest::Mergeability::Conflicting
  GREEN = Dev::Plan::PullRequest::Checks::Success
  RED = Dev::Plan::PullRequest::Checks::Failure

  # The plan with the node's PR 💥 alone: conflicting, its checks `checks` — anything but a failure.
  def conflicting_store(checks: Dev::Plan::PullRequest::Checks::Success)
    rework_store(mergeable: CONFLICTING, checks: checks)
  end

  # A `--rework --local` job of the node.
  def rework_job(summary_path: nil)
    job(bases: nil, run_url: nil, rework: true, summary_path: summary_path)
  end

  def node_issues(**options)
    RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" }, **options)
  end

  # Where the node's worktree stands under the test's dir.
  def path_of(number = 12)
    @worktrees / number.to_s
  end

  # The worktree `prepare` answers, as NodeCheckout stands one: its path,
  # branch and base known. A pass that ends built finds changes to stage,
  # none of them under .github/workflows, the base still on origin, and
  # its commit and push taken; a test about any of those states it as an
  # interaction.
  def standing_worktree(number: 12, branch: BRANCH, base: BLOCKER_BRANCH, gone: [], default_branch: "main")
    worktree = typed_mock(Dev::Plan::NodeWorktree)
    worktree.stubs(:path).returns(path_of(number))
    worktree.stubs(:branch).returns(branch)
    worktree.stubs(:base).returns(Base.new(branch: base, sha: BASE_SHA, stacked: [base] - [default_branch], gone: gone, default_branch: default_branch))
    worktree.stubs(:ensure_clean!)
    worktree.stubs(:stage_changes).returns(true)
    worktree.stubs(:withhold_workflows).returns(nil)
    worktree.stubs(:commit).returns("c0ffee")
    worktree.stubs(:push)
    worktree.stubs(:pull_request_base).returns(base)
    worktree
  end

  # The checkout the pass stands the worktree through, `prepare` answering `worktree`.
  def standing_checkout(worktree = standing_worktree, **options)
    StandingCheckout.new(worktrees: @worktrees, standing: { 12 => worktree, 13 => worktree }, **options)
  end

  # A toolchain whose `dev up` runs and whose containers go quietly; a test about either states it as an interaction.
  def quiet_toolchain
    toolchain = typed_mock(Dev::Plan::WorktreeToolchain)
    toolchain.stubs(:install).returns(true)
    toolchain.stubs(:uninstall).returns([])
    toolchain
  end

  # The pass over the roles above.
  def node_pass(store: self.store(blocker: :done), issues: node_issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new(write: { "x" => "x\n" }),
    checkout: standing_checkout, toolchain: quiet_toolchain, ui: @ui, err: @err)
    Dev::Plan::NodePass.new(
      ui: ui, graph_reader: Dev::Plan::GraphReader.new(store: store), store: store, issues: issues, pull_requests: pull_requests,
      provenance: Dev::Plan::Provenance.new(issues: issues), checkout: checkout, toolchain: toolchain, agent: agent, err: err,
    )
  end

  def notes
    @ui.events.select { |event| event.kind == :note }.map(&:text)
  end

  # The patch a pass under the App identity withholds: a workflow added.
  WORKFLOW_PATCH = <<~DIFF
    diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml
    new file mode 100644
    index 0000000..5b3f7a1
    --- /dev/null
    +++ b/.github/workflows/ci.yml
    @@ -0,0 +1 @@
    +on: push
  DIFF

  test "a built outcome: the ⏳ comment first; the worktree stood on the base as the node's branch and made runnable; the brief handed to the agent there with the node's model as the caller's; the commit as dev with the requester, pushed; the PR opened on the base with the stamp and the requester as reviewer; the ⏳ comment edited into ✅ Built with the PR; the worktree's containers and the worktree gone; the result line with model and usage; the job summary written" do
    Given
    worktree = standing_worktree
    checkout = standing_checkout(worktree)
    toolchain = quiet_toolchain
    pull_requests = RecordingNodePullRequests.new
    issues = node_issues
    agent = ScriptedAgent.new(write: { "second.txt" => "second\n" }, usage: Dev::Agent::Usage.new(used: 53_000, size: 200_000))
    summary = @dir / "summary.md"

    When
    result = node_pass(store: store, issues: issues, pull_requests: pull_requests, agent: agent, checkout: checkout, toolchain: toolchain)
      .call(job(summary_path: summary))

    Then "the ⏳ comment is the first GitHub write, and its edit into ✅ Built the only other one: one comment on the node, the terminal mark"
    issues.writes.map(&:first) == [:comment, :edit_comment]
    issues.start_comment.start_with?("> ⏳ Building – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n")
    issues.start_comment.include?("> 🗣️ Requested by `@JPDuchesne`")
    issues.comment_bodies == ["> ✅ Built – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n> https://github.com/d3mlabs/demo/pull/41"]

    # the worktree stood on the job's base as the node's branch, made runnable, the agent's work staged, committed as the pass and pushed
    checkout.prepared == [{ number: 12, branch: BRANCH, bases: [BLOCKER_BRANCH], default_branch: "main" }]
    1 * toolchain.install(path_of) >> true
    1 * worktree.ensure_clean!
    1 * worktree.stage_changes >> true
    1 * worktree.commit(COMMIT_MESSAGE, allow_empty: false) >> "c0ffee"
    1 * worktree.push
    1 * worktree.pull_request_base >> BLOCKER_BRANCH
    (path_of / "second.txt").exist? == false

    # the agent ran in the worktree, forced, under the build-node verb, the node's Model: as the caller's rung, the brief carrying the sections
    call = agent.calls.fetch(0)
    call[:cwd] == path_of.to_s
    call[:force]
    call[:verb] == "build-node"
    call[:caller_model] == "acme-mini"
    call[:model].nil?
    call[:prompt].include?("NODE d3mlabs/demo#12: Second thing")
    call[:prompt].include?("<<<DEPENDENCY d3mlabs/demo#11: First>>>\nProvides:\n- `first` — the first thing\nPR: #{PR_A}\nSummary:\nSummary of #{PR_A}\nDiff:\ndiff of #{PR_A}")
    call[:prompt].include?("TL;DR:\nShort.\nKey decisions:\n#### Decision: one\n\nYes.")
    call[:prompt].include?("implement only this node:\n- First\n- Third\n")
    call[:prompt].include?("- #{BLOCKER_BRANCH}")

    # the PR on the base, its body stamped with base sha, model and the parent's synced_at, the requester as reviewer
    open = pull_requests.writes.fetch(0)
    open[0..3] == [:open, BRANCH, BLOCKER_BRANCH, "Second thing"]
    stamp = Dev::Plan::BuildStamp.parse(open[4])
    stamp.node == ref(NODE)
    stamp.base == BASE_SHA
    stamp.model == "acme-large-v2"
    stamp.parent_synced_at == "2026-12-19T09:15:02Z"
    open[4].include?("Requested by @JPDuchesne.\n\nCloses d3mlabs/demo#12")
    pull_requests.writes.fetch(1) == [:request_reviewers, 41, ["JPDuchesne"]]

    # the result and the summary
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    result.model == "acme-large-v2"
    result.line == "{{v}} opened https://github.com/d3mlabs/demo/pull/41 — model acme-large-v2, 53000/200000 tokens"
    @ui.events.last.text == result.line
    summary.read.include?("- opened https://github.com/d3mlabs/demo/pull/41 — model acme-large-v2, 53000/200000 tokens\n- model: `acme-large-v2`\n")
    summary.read.include?("- parent `synced_at`: `2026-12-19T09:15:02Z`")

    # the containers go with the worktree, then the worktree
    1 * toolchain.uninstall(path_of) >> []
    checkout.removed == [worktree]
    !path_of.exist?
  end

  # A pass runs for an hour; the base it stood on can merge meanwhile, and
  # GitHub deletes a merged PR's branch. A PR opened on that branch is a
  # 422 — and the pass's work, pushed, goes unpublished (dev#1181's first pass).
  test "a base merged and deleted while the agent worked: the PR opens on the default branch instead, the stamp keeps the sha the pass stood on, and the line says so" do
    Given "a worktree whose base origin no longer has when the PR opens"
    worktree = standing_worktree
    pull_requests = RecordingNodePullRequests.new

    When
    result = node_pass(store: store, pull_requests: pull_requests, checkout: standing_checkout(worktree)).call(job)

    Then "the PR targets main, its stamp the base sha the tree was built on"
    1 * worktree.pull_request_base >> "main"
    open = pull_requests.writes.fetch(0)
    open[0..3] == [:open, BRANCH, "main", "Second thing"]
    Dev::Plan::BuildStamp.parse(open[4]).base == BASE_SHA
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    notes.include?("base #{BLOCKER_BRANCH} is no longer on origin — merged while the pass ran; the PR opens on main instead.")
  end

  test "a base gone from origin before the pass stood: the worktree stands on the default branch, and the pass says so" do
    Given
    worktree = standing_worktree(base: "main", gone: [BLOCKER_BRANCH])
    checkout = standing_checkout(worktree)

    When
    node_pass(store: store, checkout: checkout).call(job)

    Then
    checkout.prepared == [{ number: 12, branch: BRANCH, bases: [BLOCKER_BRANCH], default_branch: "main" }]
    notes.include?("base #{BLOCKER_BRANCH} is no longer on origin — merged; standing on main instead.")
  end

  # dev#1244: the pass's second end. The agent changed nothing and ended
  # its message on a `Complete:` line — the node's work exists already.
  test "a completion with no change: the node is closed as completed under a ➖ comment carrying the `Complete:` line's reason, the ⏳ comment edited into ✅ Closed as completed above it; nothing is committed or pushed; the worktree is gone" do
    Given
    worktree = standing_worktree
    checkout = standing_checkout(worktree)
    issues = node_issues
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: {}, text: "I read the node against the tree.\n\nComplete: the second thing shipped in demo#11's PR.\n", model: nil)

    When
    result = node_pass(issues: issues, pull_requests: pull_requests, agent: agent, checkout: checkout).call(job(bases: []))

    Then
    1 * worktree.stage_changes >> false
    0 * worktree.commit
    0 * worktree.push
    issues.writes.map(&:first) == [:comment, :comment, :close_completed, :edit_comment]
    issues.comment_bodies == [
      "> ✅ Closed as completed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a",
      "> ➖ No changes – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n\nthe second thing shipped in demo#11's PR.",
    ]
    issues.labels(ref(NODE)) == []
    pull_requests.writes.empty?
    result.pull_request_url.nil?
    result.line == "{{v}} closed d3mlabs/demo#12 as completed — the second thing shipped in demo#11's PR.; model unreported by the provider, token usage not reported"
    checkout.removed == [worktree]
    !path_of.exist?
  end

  # dev#1244: a pass with neither end. The agent changed nothing and stated
  # no completion — the work belonged elsewhere, or it stopped short — so
  # the node is not closed: it fails as any pass does, for a person to read.
  test "no change and no completion line — #{label} — is the failure, never a closure: ❌ with its reason, the `failed` label, the worktree kept, the node open" do
    Given
    worktree = standing_worktree
    checkout = standing_checkout(worktree)
    issues = node_issues
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: {}, text: text)

    When
    node_pass(issues: issues, pull_requests: pull_requests, agent: agent, checkout: checkout).call(job(bases: []))

    Then
    1 * worktree.stage_changes >> false
    0 * worktree.push
    error = raises(Dev::Plan::NodePass::NoOutcomeError)
    error.message == "the agent changed nothing and stated no completion"
    issues.writes.map(&:first) == [:comment, :edit_comment, :add_labels]
    issues.comment_bodies == ["> ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n" \
      "> the agent changed nothing and stated no completion\n> worktree: #{path_of}"]
    issues.labels(ref(NODE)) == ["failed"]
    pull_requests.writes.empty?
    checkout.removed.empty?
    path_of.directory?
    notes.include?("worktree kept at #{path_of} — `dev plan build-node` again replaces it.")

    Where
    label                               | text
    "the work belongs elsewhere"        | "There is no code to change in this repository; the node's work belongs in ai-flow."
    "a silent agent"                    | ""
    "a completion with no reason"       | "Nothing to do.\nComplete:"
    "a completion not on the last line" | "Complete: it exists.\nOn reflection, I am not sure it does."
  end

  test "a repo without a dev.yml has no toolchain to set up: the pass says so and goes on" do
    Given "a toolchain that finds nothing to set up"
    toolchain = quiet_toolchain

    When
    result = node_pass(toolchain: toolchain).call(job(bases: []))

    Then
    1 * toolchain.install(path_of) >> false
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    notes.include?("#{path_of} has no dev.yml — nothing to set up.")
  end

  test "a worktree whose `dev up` fails makes the pass refuse before the agent starts, the ❌ mark naming the tree and what up said, the worktree kept" do
    Given "a toolchain whose up fails"
    toolchain = quiet_toolchain
    refusal = Dev::Plan::WorktreeToolchain::SetupFailedError.new("`dev up` failed in #{path_of} (exit 1) — the worktree cannot run the suite:\nruby 3.4.1 is not installed")
    issues = node_issues
    agent = ScriptedAgent.new(write: { "x" => "x\n" })

    When
    node_pass(issues: issues, agent: agent, toolchain: toolchain).call(job(bases: []))

    Then
    1 * toolchain.install(path_of) >> raises(refusal)
    error = raises(Dev::Plan::WorktreeToolchain::SetupFailedError)
    error.equal?(refusal)
    agent.calls.empty?
    issues.comment_bodies == ["> ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n" \
      "> `dev up` failed in #{path_of} (exit 1) — the worktree cannot run the suite:\n> worktree: #{path_of}"]
    path_of.directory?
  end

  test "a second pass on a node whose branch already has an open PR refreshes that PR's body instead of opening another" do
    Given
    pull_requests = RecordingNodePullRequests.new(open: { BRANCH => 39 })

    When
    result = node_pass(pull_requests: pull_requests).call(job(bases: []))

    Then
    pull_requests.writes.map(&:first) == [:update_body, :request_reviewers]
    pull_requests.writes.fetch(0)[1] == 39
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/39"
  end

  # dev#1181: a dispatched pass pushes as the App, which holds no
  # `workflows` permission. Its workflow changes travel as a patch in the
  # built comment, the PR labelled, and never in the pushed tree.
  test "under the App identity a pass that touches .github/workflows/** commits the rest and leaves the workflow diff as a labelled patch: the comment holds the patch under its marker, the PR body the pointer, the label on the PR, the patch in the log" do
    Given "a worktree whose staged changes include a workflow"
    worktree = standing_worktree
    issues = node_issues
    pull_requests = RecordingNodePullRequests.new

    When
    result = node_pass(store: store, issues: issues, pull_requests: pull_requests, checkout: standing_checkout(worktree)).call(job)

    Then "the workflow diff left the index before the commit — the wall — and the commit is not empty"
    1 * worktree.withhold_workflows >> WORKFLOW_PATCH
    1 * worktree.commit(COMMIT_MESSAGE, allow_empty: true) >> "c0ffee"

    # the built comment: the 🧩 line naming the verb, the marker, the patch, which reads back as the diff
    comment = issues.comment_bodies.fetch(0)
    comment.lines.fetch(0).start_with?("> ✅ Built – ")
    comment.lines.fetch(1) == "> https://github.com/d3mlabs/demo/pull/41\n"
    comment.lines.fetch(2) == "> 🧩 Workflow patch – the changes under `.github/workflows/` await an operator: `dev plan apply-workflows https://github.com/d3mlabs/demo/pull/41`\n"
    comment.include?("\n\n<!-- dev-plan:workflows-patch -->\n<details><summary>the patch</summary>\n\n```diff\ndiff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n")
    comment.include?("+on: push\n```\n\n</details>")
    Dev::Plan::WorkflowsPatch.in_comment(comment) == result.workflows_patch
    result.workflows_patch.files == [".github/workflows/ci.yml"]

    # the label on the PR, by the PR's own number; the body points at the comment
    issues.writes.map(&:first) == [:comment, :add_labels, :edit_comment]
    issues.writes.fetch(1) == [:add_labels, "d3mlabs/demo#41", ["workflows-patch"]]
    issues.labels(ref("d3mlabs/demo#41")) == ["workflows-patch"]
    body = pull_requests.writes.fetch(0)[4]
    body.include?("🧩 The changes under `.github/workflows/` await an operator's push — `dev plan apply-workflows` on this PR; the patch is in https://github.com/d3mlabs/demo/issues/12#issuecomment-1.\n")
    Dev::Plan::WorkflowsPatch.pointed_comment(body) == "https://github.com/d3mlabs/demo/issues/12#issuecomment-1"
    Dev::Plan::BuildStamp.parse(body).node == ref(NODE)

    # the result line says what waits; the log holds the patch too
    result.line == "{{v}} opened https://github.com/d3mlabs/demo/pull/41 — model acme-large-v2, token usage not reported; 🧩 workflow patch awaits `dev plan apply-workflows https://github.com/d3mlabs/demo/pull/41`"
    @err.string.include?("--- workflow patch withheld from the commit ---\ndiff --git a/.github/workflows/ci.yml")
  end

  test "the same pass under --local withholds nothing and sets no label: the operator pushes as themselves, workflows and all" do
    Given
    worktree = standing_worktree
    issues = node_issues
    pull_requests = RecordingNodePullRequests.new

    When
    result = node_pass(store: store, issues: issues, pull_requests: pull_requests, checkout: standing_checkout(worktree)).call(job(run_url: nil))

    Then
    0 * worktree.withhold_workflows
    1 * worktree.commit(COMMIT_MESSAGE, allow_empty: false) >> "c0ffee"
    issues.writes.map(&:first) == [:comment, :edit_comment]
    issues.labels(ref("d3mlabs/demo#41")) == []
    issues.comment_bodies.fetch(0) == "> ✅ Built – on d3mlabs-buildhost's machine · dispatch 20261219T091502Z-7f3a\n> https://github.com/d3mlabs/demo/pull/41"
    Dev::Plan::WorkflowsPatch.pointed_comment(pull_requests.writes.fetch(0)[4]).nil?
    result.workflows_patch.nil?
    result.line == "{{v}} opened https://github.com/d3mlabs/demo/pull/41 — model acme-large-v2, token usage not reported"
  end

  test "a refresh pass that withholds no patch lifts a stale `workflows-patch` off the PR: this pass's head replaced the one the label was for" do
    Given
    issues = node_issues
    issues.seed_label(ref("d3mlabs/demo#39"), "workflows-patch")
    pull_requests = RecordingNodePullRequests.new(open: { BRANCH => 39 })

    When
    node_pass(issues: issues, pull_requests: pull_requests).call(job(bases: []))

    Then
    issues.writes.include?([:remove_label, "d3mlabs/demo#39", "workflows-patch"])
    issues.labels(ref("d3mlabs/demo#39")) == []
  end

  test "a label write whose readback disagrees is the typed error — #{label}: the label is the fact dependents derive from" do
    Given
    worktree = standing_worktree
    issues = node_issues(labels_stick: ["d3mlabs/demo#39"])
    issues.seed_label(ref("d3mlabs/demo#39"), "workflows-patch") if seeded
    pull_requests = RecordingNodePullRequests.new(open: { BRANCH => 39 })

    When
    node_pass(issues: issues, pull_requests: pull_requests, checkout: standing_checkout(worktree)).call(job(bases: []))

    Then
    _ * worktree.withhold_workflows >> patch
    error = raises(Dev::Plan::NodePass::LabelError)
    error.message == "https://github.com/d3mlabs/demo/pull/39 #{message}"

    Where
    label         | patch          | seeded | message
    "not added"   | WORKFLOW_PATCH | false  | "does not carry `workflows-patch` after the write"
    "not removed" | nil            | true   | "still carries `workflows-patch` after the write"
  end

  test "a patch the comment cannot hold — past GitHub's 65,536 characters — is said to be in the job log, never truncated; the label is still set" do
    Given "a workflow diff larger than a comment"
    worktree = standing_worktree
    issues = node_issues
    huge = "diff --git a/.github/workflows/big.yml b/.github/workflows/big.yml\n--- /dev/null\n+++ b/.github/workflows/big.yml\n@@ -0,0 +1,3000 @@\n" +
      (1..3000).map { |i| "+  - run: echo step-#{i}\n" }.join

    When
    result = node_pass(issues: issues, checkout: standing_checkout(worktree)).call(job(bases: []))

    Then
    _ * worktree.withhold_workflows >> huge
    comment = issues.comment_bodies.fetch(0)
    comment.size < 65_536
    comment.lines.size == 3
    comment.lines.fetch(2).start_with?("> 🧩 Workflow patch – the changes under `.github/workflows/` (#{huge.size} characters) exceed what a comment holds; the patch is in the job log")
    !comment.include?("<!-- dev-plan:workflows-patch -->")
    Dev::Plan::WorkflowsPatch.in_comment(comment).nil?
    issues.labels(ref("d3mlabs/demo#41")) == ["workflows-patch"]
    result.workflows_patch.diff == huge
  end

  test "a review request GitHub refuses is noted, not fatal: the PR is the mark" do
    When
    result = node_pass(pull_requests: RecordingNodePullRequests.new(refuse_review: true)).call(job(bases: []))

    Then
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    notes.any? { |text| text.include?("could not request a review from @JPDuchesne") }
  end

  # dev#1298: the review is asked of the requester's humans; the build
  # user and any `[bot]` login are never requested as reviewers.
  test "the review is asked of every human the requester names and of no machine user — #{label}" do
    Given
    pull_requests = RecordingNodePullRequests.new

    When
    result = node_pass(pull_requests: pull_requests).call(job(bases: [], requester: Dev::Plan::Requester.new(logins: logins)))

    Then
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    pull_requests.writes.select { |write| write.first == :request_reviewers } == (reviewers.empty? ? [] : [[:request_reviewers, 41, reviewers]])
    notes.any? { |text| text.include?("no review asked on https://github.com/d3mlabs/demo/pull/41") } == reviewers.empty?

    Where
    label                                         | logins                                                  | reviewers
    "two humans"                                  | ["JPDuchesne", "pat"]                                   | ["JPDuchesne", "pat"]
    "a human beside the build user and a bot"     | ["d3mlabs-buildhost", "JPDuchesne", "ai-flow-d3m[bot]"] | ["JPDuchesne"]
    "the build user alone, the driver's fallback" | [Dev::Plan::DriverIdentity::BUILD_USER_LOGIN]           | []
    "a bot alone, an event's sender"              | ["ai-flow-d3m[bot]"]                                    | []
  end

  test "a --local job derives its bases from the blockers' open PR heads, the job summary is skipped, the marks name the driver's machine and the start line the ref the operator typed" do
    Given
    checkout = standing_checkout
    issues = node_issues
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: { "x" => "x\n" })
    local = Dev::Plan::NodeJob.local(
      plan: ref(PLAN), node: ref(NODE), requester: OPERATOR, driver: Dev::Plan::DriverIdentity.new(login: "me"), driver_ref: "demo#12",
      dispatch_id: "20261219T091502Z-0001",
    )

    When
    node_pass(store: store, issues: issues, pull_requests: pull_requests, agent: agent, checkout: checkout).call(local)

    Then
    checkout.prepared.fetch(0).fetch(:bases) == [BLOCKER_BRANCH]
    issues.start_comment.lines.map(&:chomp).take(2) == [
      "> ⏳ Building – on me's machine · dispatch 20261219T091502Z-0001",
      "> 🎮 Driven by `dev plan build demo#12 --local` on me's machine",
    ]
    issues.comment_bodies == ["> ✅ Built – on me's machine · dispatch 20261219T091502Z-0001\n> https://github.com/d3mlabs/demo/pull/41"]
    agent.calls.fetch(0)[:prompt].include?("- #{BLOCKER_BRANCH}")
    pull_requests.writes.fetch(0)[2] == BLOCKER_BRANCH
  end

  test "a failure after the start comment edits it into the one ❌ mark with the reason's first line and the kept worktree, labels the node `failed` beside it, notes the tree, and re-raises" do
    Given "an agent whose turn ends without completing, after editing"
    checkout = standing_checkout
    issues = node_issues

    When
    node_pass(issues: issues, agent: ScriptedAgent.new(write: { "half.txt" => "half\n" }, stop: "refusal"), checkout: checkout).call(job(bases: []))

    Then
    error = raises(Dev::Plan::NodePass::AgentStoppedError)
    error.message.include?("refusal")
    issues.writes.map(&:first) == [:comment, :edit_comment, :add_labels]
    issues.writes.fetch(2) == [:add_labels, NODE, ["failed"]]
    issues.labels(ref(NODE)) == ["failed"]
    issues.comment_bodies == ["> ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n" \
      "> the agent stopped without completing (refusal)\n> worktree: #{path_of}"]
    notes.include?("worktree kept at #{path_of} — `dev plan build-node` again replaces it.")

    # the worktree stays, the agent's half-done edit in it
    checkout.removed.empty?
    (path_of / "half.txt").exist?
  end

  # plans#133: a node that is running again never reads failed. The label
  # is on GitHub alone here — set after the driver's read, as a hand or a
  # racing pass would — so the preflight, which reads the store, lets the
  # pass through and the ⏳ step finds it.
  test "the ⏳ step takes a `failed` label off the node, so a node running again never reads failed; a node without one gets no label write" do
    Given
    issues = node_issues
    issues.seed_label(ref(NODE), "failed") if labelled

    When
    node_pass(issues: issues).call(job(bases: []))

    Then
    issues.writes.map(&:first) == writes
    issues.labels(ref(NODE)) == []

    Where
    labelled | writes
    true     | [:comment, :remove_label, :edit_comment]
    false    | [:comment, :edit_comment]
  end

  test "a `failed` label write whose readback disagrees is the typed error — #{label}: the label is what every surface derives from" do
    Given "a labels API whose writes change nothing"
    issues = node_issues(labels_stick: [NODE])
    issues.seed_label(ref(NODE), "failed") if seeded

    When
    node_pass(issues: issues, agent: ScriptedAgent.new(write: { "x" => "x\n" }, stop: stop)).call(job(bases: []))

    Then "the ❌ mark names the failure the pass ended on; a failure under the label write is its cause"
    error = raises(Dev::Plan::NodePass::LabelError)
    error.message == "#{NODE} #{message}"
    error.cause.class == cause
    issues.comment_bodies.fetch(0).start_with?("> ❌ Failed – ")
    issues.comment_bodies.fetch(0).include?(reason)

    Where
    label         | seeded | stop       | message                                   | cause                                  | reason
    "not added"   | false  | "refusal"  | "does not carry `failed` after the write" | Dev::Plan::NodePass::AgentStoppedError | "the agent stopped without completing (refusal)"
    "not removed" | true   | "end_turn" | "still carries `failed` after the write"  | NilClass                               | "still carries `failed` after the write"
  end

  test "a worktree git refuses to remove after the PR is open is noted, never a failure: the PR is the mark" do
    Given "a checkout that refuses the removal, as git does a locked tree"
    issues = node_issues

    When
    result = node_pass(issues: issues, checkout: standing_checkout(refuse_removal: true)).call(job(bases: []))

    Then
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    issues.comment_bodies.size == 1
    notes.any? { |text| text.start_with?("{{x}} could not remove the worktree at #{path_of}: ") }
    path_of.directory?
  end

  test "a checkout that is not a repository fails the pass after the start comment, the ❌ mark without a worktree line" do
    Given
    issues = node_issues

    When
    node_pass(issues: issues, agent: ScriptedAgent.new, checkout: standing_checkout(repository: false)).call(job(bases: []))

    Then
    raises Dev::Lifecycle::Git::CommandFailedError
    issues.comment_bodies.size == 1
    issues.comment_bodies.fetch(0).start_with?("> ❌ Failed – ")
    !issues.comment_bodies.fetch(0).include?("worktree:")
  end

  test "a failure before the worktree exists leaves a ❌ mark without a worktree line" do
    Given "GitHub cannot say the default branch"
    checkout = standing_checkout
    issues = node_issues
    issues.define_singleton_method(:default_branch) { |_repo| raise Dev::Plan::Issues::Error, "HTTP 500" }

    When
    node_pass(issues: issues, agent: ScriptedAgent.new, checkout: checkout).call(job(bases: []))

    Then
    raises Dev::Plan::Issues::Error
    issues.comment_bodies == ["> ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n> HTTP 500"]
    checkout.prepared.empty?
    !path_of.exist?
  end

  test "re-dispatch of a node whose worktree a failed pass kept replaces it, noting so, and ends built with the worktree gone" do
    Given "the worktree a failed pass left, half-done work in it"
    path_of.mkpath
    (path_of / "half.txt").write("half\n")
    checkout = standing_checkout

    When "the node is dispatched again"
    result = node_pass(agent: ScriptedAgent.new(write: { "whole.txt" => "whole\n" }), checkout: checkout).call(job(bases: []))

    Then
    notes.include?("replacing the worktree a previous pass left at #{path_of}.")
    checkout.prepared.size == 1
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    checkout.removed.size == 1
    !path_of.exist?
  end

  test "a ⏳ comment gone by the end of a built pass (a 404 on the edit) gets the ✅ mark appended as a comment of its own, and the result line says so" do
    Given "GitHub answering the edit as it does for a deleted comment"
    issues = node_issues(editable: false)

    When
    result = node_pass(issues: issues).call(job(bases: []))

    Then
    issues.writes.map(&:first) == [:comment, :comment]
    issues.comment_bodies.fetch(1) == "> ✅ Built – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n> https://github.com/d3mlabs/demo/pull/41"
    result.line == "{{v}} opened https://github.com/d3mlabs/demo/pull/41 — model acme-large-v2, token usage not reported; " \
      "the ⏳ comment could not be edited, so the mark is a new comment"
    notes.any? { |text| text.start_with?("{{x}} could not edit the ⏳ comment on d3mlabs/demo#12 (") }
    @ui.events.last.text == result.line
    !path_of.exist?
  end

  test "a ⏳ comment gone by a failed pass's end gets the ❌ mark appended; a mark GitHub refuses altogether is noted and does not hide the pass's own failure" do
    Given "GitHub answering the edit as it does for a deleted comment, and refusing every comment after the first"
    issues = node_issues(editable: false, comments_allowed: 1)

    When
    node_pass(issues: issues, agent: ScriptedAgent.new(stop: "refusal")).call(job(bases: []))

    Then "the label is still written: the comment is the reason, the label the state"
    raises Dev::Plan::NodePass::AgentStoppedError
    issues.writes.map(&:first) == [:comment, :add_labels]
    issues.labels(ref(NODE)) == ["failed"]
    issues.comment_bodies.size == 1
    notes.any? { |text| text.include?("could not edit the ⏳ comment on d3mlabs/demo#12") }
    notes.any? { |text| text.include?("could not leave the mark on d3mlabs/demo#12") }
  end

  test "a preflight refusal — #{label} — raises before any GitHub write or worktree" do
    Given
    checkout = standing_checkout
    issues = RecordingNodeIssues.new
    agent = ScriptedAgent.new

    When
    node_pass(store: plan_store(label), issues: issues, agent: agent, checkout: checkout).call(job)

    Then
    error = raises(error_class)
    error.message.include?(words)
    issues.writes.empty?
    agent.calls.empty?
    checkout.prepared.empty?

    Where
    label                    | error_class                           | words
    "a manual node"          | Dev::Plan::NodePass::ManualNodeError  | "`manual` label"
    "a held node"            | Dev::Plan::NodePass::NotReadyError    | "is held"
    "a failed node"          | Dev::Plan::NodePass::NotReadyError    | "carries the `failed` label — `dev plan resume d3mlabs/demo#12` clears it"
    "a blocked node"         | Dev::Plan::NodePass::NotReadyError    | "blocked by demo#11 (ready)"
    "a built node"           | Dev::Plan::NodePass::NotReadyError    | "is built (https://github.com/d3mlabs/demo/pull/5)"
    "a done node"            | Dev::Plan::NodePass::NotReadyError    | "is done"
    "not a node of the plan" | Dev::Plan::NodePass::NotANodeError    | "is not a node of d3mlabs/demo#10"
  end

  # The plan each preflight refusal is read from, by its label.
  def plan_store(label)
    case label
    when "a manual node" then store(node_labels: ["manual"])
    when "a held node" then store(node_labels: ["held"])
    when "a failed node" then store(node_labels: ["failed"], blocker: :done)
    when "a blocked node" then store(blocker: :ready)
    when "a built node"
      store.add(NODE, title: "Second thing", parent: PLAN,
        pull_request: PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/demo/pull/5", head: "ai/12-x"))
    when "a done node" then store(node_closure: Dev::Plan::Closure::Completed)
    when "not a node of the plan" then store.add(NODE, title: "Elsewhere", parent: "d3mlabs/demo#99")
    else raise ArgumentError, label
    end
  end

  test "a leaf is built as its own plan: the node ref equal to the plan's, no ancestors, no siblings" do
    Given
    leaf = FakePlanStore.new.add("d3mlabs/demo#7", title: "A bug", body: "# A bug\n\nFix it.\n")
    agent = ScriptedAgent.new(write: { "fix.txt" => "fixed\n" })
    worktree = standing_worktree(number: 7, branch: "ai/7-a-bug", base: "main")
    checkout = StandingCheckout.new(worktrees: @worktrees, standing: { 7 => worktree })
    leaf_job = Dev::Plan::NodeJob.new(
      plan: ref("d3mlabs/demo#7"), node: ref("d3mlabs/demo#7"), bases: [], requester: OPERATOR, driver: DRIVER, dispatch_id: "20261219T091502Z-0001",
      model: nil,
      driver_run: nil, run_url: nil, summary_path: nil,
    )

    When
    result = node_pass(store: leaf, issues: RecordingNodeIssues.new, agent: agent, checkout: checkout).call(leaf_job)

    Then
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    checkout.prepared == [{ number: 7, branch: "ai/7-a-bug", bases: [], default_branch: "main" }]
    agent.calls.fetch(0)[:prompt].include?("BACKGROUND — none: this node is a plan of its own.")
    agent.calls.fetch(0)[:prompt].include?("implement only this node:\n(none)")
  end

  # --- the rework pass (dev#1333) ----------------------------------------

  # The rework pass over the scripted worktree, every move of the pass
  # logged to `log` in order — the worktree's, the rebase's, the agent's
  # turns, `dev up`. `rebase` is the scripted rebase the worktree
  # answers, or the error it raises; `carried` and `withheld` the
  # workflow diffs the worktree answers a pass under the App (dev#1339);
  # `store` the plan, its PR's standing what the rework reads (dev#1378).
  def rework_pass(rebase, log:, issues: node_issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new(write: { "x" => "x\n" }),
    changes: [true], carried: nil, withheld: nil, store: rework_store)
    worktree = ReworkWorktree.new(path: path_of, branch: BRANCH, sha: BASE_SHA, rebase: rebase, log: log, changes: changes, carried: carried, withheld: withheld)
    checkout = standing_checkout(worktree)
    agent.during = -> { log << :agent }
    pass = node_pass(store: store, issues: issues, pull_requests: pull_requests, agent: agent, checkout: checkout, toolchain: LoggingToolchain.new(log: log))
    [pass, checkout]
  end

  # A `--rework` job under the plan workflow's job: the App's identity.
  def dispatched_rework_job
    job(bases: nil, run_url: RUN, rework: true)
  end

  # The PR body a rework refreshes: the node's PR number, the stamp on the
  # base the rebase landed on, the fork-point marker with it.
  def rework_body(write, patch_comment_url: nil)
    write[0..1] == [:update_body, 41] &&
      Dev::Plan::BuildStamp.parse(write[2]).base == ScriptedRebase::BASE_HEAD &&
      write[2].include?(Dev::Plan::ForkPointMarker.new(node: ref(NODE), base: ScriptedRebase::BASE_HEAD).to_s) &&
      Dev::Plan::WorkflowsPatch.pointed_comment(write[2]) == patch_comment_url
  end

  test "a rework whose rebase applies cleanly: ⏳ Reworking first; the branch's head read as dev's; the worktree stood on the PR's head, rebased onto the PR's base as GitHub names it, made runnable, the fix-loop brief handed to the agent; the commit pushed back under the lease of the head stood on; no PR opened, the PR's body restamped on the base's head; ✅ Built with the PR and the rebase's line; the worktree gone; the result line" do
    Given "the PR targets the blocker's branch"
    log = []
    issues = node_issues
    pull_requests = RecordingNodePullRequests.new(base: BLOCKER_BRANCH)
    agent = ScriptedAgent.new(write: { "second.txt" => "fixed\n" }, usage: Dev::Agent::Usage.new(used: 53_000, size: 200_000))
    pass, checkout = rework_pass(ScriptedRebase.new(base: BLOCKER_BRANCH, log: log), log: log, issues: issues, pull_requests: pull_requests, agent: agent)

    When
    result = pass.call(rework_job)

    Then "the order: clean, rebase, up, agent, stage, commit, push under the lease; nothing stripped or withheld under --local"
    log == [:ensure_clean, [:rebase, BLOCKER_BRANCH], [:up, path_of], :agent, :stage, [:commit, REWORK_COMMIT_MESSAGE, false], [:push, BASE_SHA]]
    checkout.heads_read == [BRANCH]
    checkout.reworked == [{ number: 12, branch: BRANCH, default_branch: "main" }]
    checkout.prepared.empty?

    # the marks: one comment, edited; the PR's one write its body, restamped, without a patch pointer
    issues.writes.map(&:first) == [:comment, :edit_comment]
    issues.start_comment.start_with?("> ⏳ Reworking – on d3mlabs-buildhost's machine · dispatch 20261219T091502Z-7f3a\n")
    issues.comment_bodies == ["> ✅ Built – on d3mlabs-buildhost's machine · dispatch 20261219T091502Z-7f3a\n> #{NODE_PR}\n> rebased onto #{BLOCKER_BRANCH} cleanly"]
    pull_requests.writes.size == 1
    rework_body(pull_requests.writes.fetch(0))
    issues.labels(ref("d3mlabs/demo#41")) == []

    # the one agent turn: the fix-loop brief, the rebase's outcome in it, in the worktree under the node's model
    agent.calls.size == 1
    call = agent.calls.fetch(0)
    call[:cwd] == path_of.to_s
    call[:caller_model] == "acme-mini"
    call[:prompt].include?("REWORK — the checkout is #{BRANCH}, the branch of PR #{NODE_PR}, rebased onto #{BLOCKER_BRANCH} cleanly.")
    call[:prompt].include?(Dev::Plan::Brief::REWORK_ENDS_RULE)
    !call[:prompt].include?(Dev::Plan::Brief::RESOLUTION_RULE)

    # the result and the tree
    result.pull_request_url == NODE_PR
    result.line == "{{v}} reworked #{NODE_PR} — rebased onto #{BLOCKER_BRANCH} cleanly; model acme-large-v2, 53000/200000 tokens"
    checkout.removed.size == 1
    !path_of.exist?
  end

  test "a rework whose rebase stops on conflicts: the agent's first turn is the resolution brief over the unmerged paths, then the tree is staged and the rebase continued before `dev up` and the fix loop; the built mark counts the conflicts resolved" do
    Given
    log = []
    issues = node_issues
    agent = ScriptedAgent.new(write: { "lib/a.rb" => "resolved\n" })
    rebase = ScriptedRebase.new(base: "main", log: log, conflicts: ["lib/a.rb", "test/a_test.rb"])
    pass, = rework_pass(rebase, log: log, issues: issues, agent: agent, changes: [true, false])

    When
    result = pass.call(rework_job)

    Then "the resolution turn runs before anything else; the second stage finds nothing, so the rebased head is pushed without a commit"
    log == [:ensure_clean, [:rebase, "main"], :agent, :stage, :continue, [:up, path_of], :agent, :stage, [:push, BASE_SHA]]
    notes.include?("the rebase stopped on lib/a.rb, test/a_test.rb — the agent resolves the markers before anything else runs.")

    # two turns: the resolution brief, then the fix loop's
    agent.calls.size == 2
    resolution = agent.calls.fetch(0)[:prompt]
    resolution.include?("being rebased onto main: git stopped on 2 conflicts; these paths carry conflict markers:\n- lib/a.rb\n- test/a_test.rb")
    resolution.include?(Dev::Plan::Brief::RESOLUTION_RULE)
    !resolution.include?("run every check the repository configures")
    fix_loop = agent.calls.fetch(1)[:prompt]
    fix_loop.include?("rebased onto main — 2 conflicts resolved in the turn before this one (lib/a.rb, test/a_test.rb); the rebase is continued.")
    fix_loop.include?(Dev::Plan::Brief::REWORK_ENDS_RULE)

    issues.comment_bodies == ["> ✅ Built – on d3mlabs-buildhost's machine · dispatch 20261219T091502Z-7f3a\n> #{NODE_PR}\n> rebased onto main — 2 conflicts resolved (lib/a.rb, test/a_test.rb)"]
    result.line == "{{v}} reworked #{NODE_PR} — rebased onto main — 2 conflicts resolved (lib/a.rb, test/a_test.rb); model acme-large-v2, token usage not reported"
  end

  # dev#1339: the dispatched rework runs as the App, which cannot push
  # workflows — what the rebased commit carried is taken out of it and
  # rides the pass's patch with the agent's own.
  test "a dispatched rework whose rebased commit carries a workflow change: stripped out of the commit after the rebase and named in the brief; withheld again after the agent's turn as the pass's patch under the built comment; the PR's body restamped and pointing at it, the PR labelled `workflows-patch`; the result line says the patch awaits" do
    Given
    log = []
    issues = node_issues
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: { "second.txt" => "fixed\n" })
    pass, = rework_pass(ScriptedRebase.new(base: "main", log: log), log: log, issues: issues, pull_requests: pull_requests, agent: agent,
      carried: WORKFLOW_PATCH, withheld: WORKFLOW_PATCH)

    When
    result = pass.call(dispatched_rework_job)

    Then "the strip follows the rebase, against the base's head; the withhold follows the stage; the commit is the rest"
    log == [
      :ensure_clean, [:rebase, "main"], [:strip, ScriptedRebase::BASE_HEAD], [:up, path_of], :agent, :stage, :withhold,
      [:commit, REWORK_COMMIT_MESSAGE, false], [:push, BASE_SHA],
    ]
    notes.include?("🧩 carrying .github/workflows/ci.yml across the rebase uncommitted — the App identity cannot push workflows; the pass withholds them again as its patch.")
    notes.include?("🧩 withholding .github/workflows/ci.yml from the commit — the App identity cannot push workflows; the patch rides the built comment.")

    # the brief names the carried files and tells the agent to leave them be
    prompt = agent.calls.fetch(0)[:prompt]
    prompt.include?("REWORK — the checkout is #{BRANCH}, the branch of PR #{NODE_PR}, rebased onto main cleanly.\n\nThe PR's changes under `.github/workflows/` stand uncommitted in the tree")
    prompt.include?("do not revert them.\n- .github/workflows/ci.yml")

    # the marks: the label on the PR before the comment's edit; the built comment under the run with the rebase's line, the 🧩 line and the patch
    issues.writes.map(&:first) == [:comment, :add_labels, :edit_comment]
    issues.writes.fetch(1) == [:add_labels, "d3mlabs/demo#41", ["workflows-patch"]]
    issues.start_comment.start_with?("> ⏳ Reworking – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n")
    comment = issues.comment_bodies.fetch(0)
    comment.lines.first(4) == [
      "> ✅ Built – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n",
      "> #{NODE_PR}\n",
      "> rebased onto main cleanly\n",
      "> 🧩 Workflow patch – the changes under `.github/workflows/` await an operator: `dev plan apply-workflows #{NODE_PR}`\n",
    ]
    Dev::Plan::WorkflowsPatch.in_comment(comment) == result.workflows_patch
    result.workflows_patch.files == [".github/workflows/ci.yml"]

    # the PR's body: restamped on the base's head, pointing at the comment holding the patch
    pull_requests.writes.size == 1
    rework_body(pull_requests.writes.fetch(0), patch_comment_url: "https://github.com/d3mlabs/demo/issues/12#issuecomment-1")
    result.line == "{{v}} reworked #{NODE_PR} — rebased onto main cleanly; model acme-large-v2, token usage not reported; 🧩 workflow patch awaits `dev plan apply-workflows #{NODE_PR}`"
    @err.string.include?("--- workflow patch withheld from the commit ---\ndiff --git a/.github/workflows/ci.yml")
  end

  test "a dispatched rework whose branch carries no workflow change strips nothing, briefs nothing of it, and lifts a stale `workflows-patch` off the PR; with only the rebase to push, no commit is made" do
    Given
    log = []
    issues = node_issues
    issues.seed_label(ref("d3mlabs/demo#41"), "workflows-patch")
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: {})
    pass, = rework_pass(ScriptedRebase.new(base: "main", log: log), log: log, issues: issues, pull_requests: pull_requests, agent: agent, changes: [false])

    When
    result = pass.call(dispatched_rework_job)

    Then
    log == [:ensure_clean, [:rebase, "main"], [:strip, ScriptedRebase::BASE_HEAD], [:up, path_of], :agent, :stage, :withhold, [:push, BASE_SHA]]
    notes.none? { |note| note.include?("🧩") }
    !agent.calls.fetch(0)[:prompt].include?("stand uncommitted in the tree")
    issues.writes.map(&:first) == [:comment, :remove_label, :edit_comment]
    issues.labels(ref("d3mlabs/demo#41")) == []
    rework_body(pull_requests.writes.fetch(0))
    result.workflows_patch.nil?
    result.line == "{{v}} reworked #{NODE_PR} — rebased onto main cleanly; model acme-large-v2, token usage not reported"
  end

  test "a resolution the rebase refuses to continue on — #{label} — fails the pass with the rebase's words: ❌ with them and the kept worktree, the `failed` label, no `dev up`, no second turn, no push" do
    Given
    log = []
    issues = node_issues
    agent = ScriptedAgent.new(write: {})
    pass, checkout = rework_pass(ScriptedRebase.new(base: "main", log: log, conflicts: ["lib/a.rb"], refusal: refusal), log: log, issues: issues, agent: agent)

    When
    pass.call(rework_job)

    Then
    error = raises(refusal.class)
    error.equal?(refusal)
    log == [:ensure_clean, [:rebase, "main"], :agent, :stage, :continue, :abort]
    agent.calls.size == 1
    issues.writes.map(&:first) == [:comment, :edit_comment, :add_labels]
    issues.comment_bodies == ["> ❌ Failed – on d3mlabs-buildhost's machine · dispatch 20261219T091502Z-7f3a\n> #{refusal.message}\n> worktree: #{path_of}"]
    issues.labels(ref(NODE)) == ["failed"]
    checkout.removed.empty?
    path_of.directory?

    Where
    label                    | refusal
    "markers left"           | Dev::Plan::Rebase::UnresolvedError.new("the rebase onto main was left unresolved (lib/a.rb) — aborted; the branch is as it was")
    "git refuses --continue" | Dev::Plan::Rebase::ContinueFailedError.new("git rebase --continue failed in /w: error — aborted; the branch is as it was")
  end

  test "an agent that stops during the resolution turn leaves the rebase aborted — the branch as it was, not mid-rebase — and the pass fails on the stop" do
    Given
    log = []
    issues = node_issues
    pass, = rework_pass(ScriptedRebase.new(base: "main", log: log, conflicts: ["lib/a.rb"]), log: log, issues: issues, agent: ScriptedAgent.new(write: {}, stop: "refusal"))

    When
    pass.call(rework_job)

    Then
    error = raises(Dev::Plan::NodePass::AgentStoppedError)
    error.message == "the agent stopped without completing (refusal)"
    log == [:ensure_clean, [:rebase, "main"], :agent, :abort]
    issues.comment_bodies.fetch(0).lines.fetch(1) == "> the agent stopped without completing (refusal)\n"
  end

  test "a rebase that stops for any reason but conflicts fails the pass before the agent starts, the ❌ mark carrying git's words, nothing pushed" do
    Given
    failure = Dev::Plan::Rebase::FailedError.new("git rebase --onto origin/main abc failed in /w: error: cannot rebase: You have unstaged changes. — aborted; the branch is as it was")
    issues = node_issues
    agent = ScriptedAgent.new
    log = []
    pass, = rework_pass(failure, log: log, issues: issues, agent: agent)

    When
    pass.call(rework_job)

    Then
    error = raises(Dev::Plan::Rebase::FailedError)
    error.equal?(failure)
    log == [:ensure_clean, [:rebase, "main"]]
    agent.calls.empty?
    issues.comment_bodies.fetch(0).start_with?("> ❌ Failed – on d3mlabs-buildhost's machine · dispatch 20261219T091502Z-7f3a\n> #{failure.message}\n")
  end

  test "a rework's preflight refusal — #{label} — raises before any GitHub write or worktree, under --local and under a job alike" do
    Given
    checkout = standing_checkout(head: head)
    issues = node_issues
    agent = ScriptedAgent.new
    plan = pull_request == :none ? store(blocker: :done) : rework_store(merged: pull_request == :merged)

    When
    node_pass(store: plan, issues: issues, agent: agent, checkout: checkout).call(local ? rework_job : dispatched_rework_job)

    Then
    error = raises(error_class)
    error.message == message
    issues.writes.empty?
    agent.calls.empty?
    checkout.reworked.empty?
    checkout.prepared.empty?

    Where
    label                                    | local | pull_request | head                       | error_class                              | message
    "a node with no PR"                      | true  | :none        | StandingCheckout::DEV_HEAD | Dev::Plan::NodePass::NoPullRequestError  | "d3mlabs/demo#12 is ready with no open PR — nothing to rework"
    "a node whose PR merged"                 | true  | :merged      | StandingCheckout::DEV_HEAD | Dev::Plan::NodePass::NoPullRequestError  | "d3mlabs/demo#12 is done with no open PR — nothing to rework"
    "a branch whose head a person committed" | true  | :open        | TAKEN_HEAD                 | Dev::Plan::NodePass::BranchTakenError    | "#{BRANCH} was taken: its head 5eaf00d is Jo <jo@example.com>'s commit, not dev's — #{NODE_PR} is theirs to finish; a rework runs on a branch of dev's commits alone"
    "the same, under a job"                  | false | :open        | TAKEN_HEAD                 | Dev::Plan::NodePass::BranchTakenError    | "#{BRANCH} was taken: its head 5eaf00d is Jo <jo@example.com>'s commit, not dev's — #{NODE_PR} is theirs to finish; a rework runs on a branch of dev's commits alone"
    "a branch gone from origin"              | true  | :open        | nil                        | Dev::Plan::NodeCheckout::BranchGoneError | "origin no longer has #{BRANCH} — nothing to rework"
  end

  test "a dispatched rework is the same pass as a local one: no refusal for the job, the App's run on the ⏳ mark, the checks on the branch's head and the PR alike" do
    Given
    log = []
    issues = node_issues
    pass, checkout = rework_pass(ScriptedRebase.new(base: "main", log: log), log: log, issues: issues)

    When
    result = pass.call(dispatched_rework_job)

    Then
    checkout.heads_read == [BRANCH]
    issues.start_comment.start_with?("> ⏳ Reworking – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n")
    result.pull_request_url == NODE_PR
    log.include?([:push, BASE_SHA])
  end

  # --- the rebase alone (dev#1378) ---------------------------------------

  # A 💥-only PR whose rebase applied cleanly has nothing for a turn to
  # fix: the pass pushes the rebased branch and the PR's CI judges it.
  test "a rework of a 💥-only PR (#{label}) whose rebase applies cleanly is a rebase alone: `dev up` run, no brief assembled and no agent run, the rebased head pushed under the lease with no commit; ✅ Built naming the rebase and no agent turn; the stamp's model `none`; the job summary saying the pass was a rebase alone" do
    Given "the PR conflicts, its checks #{label}"
    log = []
    issues = node_issues
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new
    summary = @dir / "summary.md"
    pass, checkout = rework_pass(ScriptedRebase.new(base: "main", log: log), log: log, issues: issues, pull_requests: pull_requests, agent: agent,
      changes: [false], store: conflicting_store(checks: checks))

    When
    result = pass.call(rework_job(summary_path: summary))

    Then "the order: clean, rebase, up, stage, push — no agent between"
    log == [:ensure_clean, [:rebase, "main"], [:up, path_of], :stage, [:push, BASE_SHA]]
    agent.calls.empty?
    notes.include?("#{NODE_PR} was 💥 alone and the rebase applied cleanly — no agent turn: the PR's CI judges the rebased tree.")
    @ui.events.none? { |event| event.text.to_s.include?("Assembling") }

    # the marks: ⏳ Reworking edited into ✅ Built with the PR and the rebase's line ending on no agent turn
    issues.writes.map(&:first) == [:comment, :edit_comment]
    issues.start_comment.start_with?("> ⏳ Reworking – on d3mlabs-buildhost's machine · dispatch 20261219T091502Z-7f3a\n")
    issues.comment_bodies == ["> ✅ Built – on d3mlabs-buildhost's machine · dispatch 20261219T091502Z-7f3a\n> #{NODE_PR}\n> rebased onto main cleanly — no agent turn"]

    # the PR's body restamped on the base's head, its model `none`, read back by the stamp's pattern
    pull_requests.writes.size == 1
    rework_body(pull_requests.writes.fetch(0))
    pull_requests.writes.fetch(0)[2].include?("model:none ")
    Dev::Plan::BuildStamp.parse(pull_requests.writes.fetch(0)[2]).model.nil?

    # the result, the record of the run, the tree
    result.rebase_alone
    result.model.nil?
    result.pull_request_url == NODE_PR
    result.line == "{{v}} reworked #{NODE_PR} — rebased onto main cleanly — no agent turn; the PR's CI judges the rebased tree"
    summary.read == <<~SUMMARY
      ### `dev plan build-node #{PLAN} #{NODE}`

      - reworked #{NODE_PR} — rebased onto main cleanly — no agent turn; the PR's CI judges the rebased tree
      - model: `none — a rebase alone, no agent turn`
      - base: `#{ScriptedRebase::BASE_HEAD}`
      - parent `synced_at`: `2026-12-19T09:15:02Z`
      - dispatch: `20261219T091502Z-7f3a`
    SUMMARY
    checkout.removed.size == 1
    !path_of.exist?

    Where
    label       | checks
    "green"     | Dev::Plan::PullRequest::Checks::Success
    "pending"   | Dev::Plan::PullRequest::Checks::Pending
    "unchecked" | Dev::Plan::PullRequest::Checks::None
  end

  test "the turns a rework runs are decided by the PR's standing and the rebase's stop — #{label}: #{turns} agent #{turns == 1 ? "turn" : "turns"}, the push either way" do
    Given
    log = []
    agent = ScriptedAgent.new(write: {})
    rebase = ScriptedRebase.new(base: "main", log: log, conflicts: conflicts)
    pass, = rework_pass(rebase, log: log, agent: agent, changes: [false, false], store: rework_store(mergeable: mergeable, checks: checks))

    When
    result = pass.call(rework_job)

    Then
    agent.calls.size == turns
    log.count(:agent) == turns
    log.last == [:push, BASE_SHA]
    result.rebase_alone == turns.zero?
    result.line.include?("no agent turn") == turns.zero?
    result.line.include?("model acme-large-v2") == !turns.zero?

    Where
    label                                              | mergeable   | checks | conflicts    | turns
    "💥 alone, the rebase clean"                        | CONFLICTING | GREEN  | []           | 0
    "💥 alone, the rebase stopped"                      | CONFLICTING | GREEN  | ["lib/a.rb"] | 2
    "❌ alone, the rebase clean"                        | MERGEABLE   | RED    | []           | 1
    "❌ and 💥, the rebase clean"                        | CONFLICTING | RED    | []           | 1
    "❌ and 💥, the rebase stopped"                      | CONFLICTING | RED    | ["lib/a.rb"] | 2
    "a hand's ask on a mergeable PR, the rebase clean" | MERGEABLE   | GREEN  | []           | 1
  end

  test "a dispatched rebase alone of a branch carrying a workflow change: stripped after the rebase, withheld again as the pass's patch without a commit, the PR labelled and its body pointing at the comment — the App's identity carries the change across with no agent turn" do
    Given
    log = []
    issues = node_issues
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new
    pass, = rework_pass(ScriptedRebase.new(base: "main", log: log), log: log, issues: issues, pull_requests: pull_requests, agent: agent,
      changes: [false], carried: WORKFLOW_PATCH, withheld: WORKFLOW_PATCH, store: conflicting_store)

    When
    result = pass.call(dispatched_rework_job)

    Then
    log == [:ensure_clean, [:rebase, "main"], [:strip, ScriptedRebase::BASE_HEAD], [:up, path_of], :stage, :withhold, [:push, BASE_SHA]]
    agent.calls.empty?
    issues.writes.map(&:first) == [:comment, :add_labels, :edit_comment]
    issues.labels(ref("d3mlabs/demo#41")) == ["workflows-patch"]
    issues.comment_bodies.fetch(0).lines.first(4) == [
      "> ✅ Built – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n",
      "> #{NODE_PR}\n",
      "> rebased onto main cleanly — no agent turn\n",
      "> 🧩 Workflow patch – the changes under `.github/workflows/` await an operator: `dev plan apply-workflows #{NODE_PR}`\n",
    ]
    rework_body(pull_requests.writes.fetch(0), patch_comment_url: "https://github.com/d3mlabs/demo/issues/12#issuecomment-1")
    result.rebase_alone
    result.workflows_patch.files == [".github/workflows/ci.yml"]
    result.line == "{{v}} reworked #{NODE_PR} — rebased onto main cleanly — no agent turn; the PR's CI judges the rebased tree; " \
      "🧩 workflow patch awaits `dev plan apply-workflows #{NODE_PR}`"
  end

  # --- over a real checkout ---------------------------------------------

  test "over a real checkout, a built outcome end to end: the worktree under the clone's common dir on the base, `dev up` run there first, the agent's file committed as dev and pushed to origin on the node's branch with the base's file, the PR stamped with the base's sha, the worktree and its branch gone, the clone never touched" do
    Given
    origin, clone = fixture(branches: { BLOCKER_BRANCH => "first.txt" })
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: { "second.txt" => "second\n" })
    before = snapshot(clone)

    When
    result = real_node_pass(store: store, pull_requests: pull_requests, agent: agent, clone: clone).call(job)

    Then "`dev up` ran in the worktree before the agent did"
    (@dir / "up.cwd").read.lines.map(&:chomp) == [worktree_of(clone.realpath).to_s]
    agent.calls.fetch(0)[:cwd] == worktree_of(clone).to_s

    # the branch on origin carries the base's file and the agent's, committed as dev
    git(origin, "ls-tree", "--name-only", BRANCH).lines.map(&:strip).sort == %w[.gitignore README.md dev.yml first.txt second.txt]
    git(origin, "log", "-1", "--format=%an|%s|%b", BRANCH).strip == "dev|dev plan build-node: Second thing|Requested by @JPDuchesne\nDriver @d3mlabs-buildhost"

    # the PR on the base, stamped with the base's sha
    open = pull_requests.writes.fetch(0)
    open[0..3] == [:open, BRANCH, BLOCKER_BRANCH, "Second thing"]
    Dev::Plan::BuildStamp.parse(open[4]).base == git(origin, "rev-parse", BLOCKER_BRANCH)
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"

    # the worktree and its local branch are gone; the operator's clone is exactly as it was
    !worktree_of(clone).exist?
    git(clone, "worktree", "list").lines.size == 1
    git(clone, "branch", "--list", BRANCH) == ""
    snapshot(clone) == before
    !(clone / "second.txt").exist?
  end

  test "over a real checkout, the operator's tree is never inspected: a clone that is dirty and on another branch builds the node all the same, and is left as it was" do
    Given "the operator mid-work in the clone"
    _origin, clone = fixture
    git(clone, "checkout", "-q", "-b", "work")
    (clone / "README.md").write("edited by the operator\n")
    (clone / "wip.txt").write("wip\n")
    before = snapshot(clone)

    When
    result = real_node_pass(clone: clone).call(job(bases: []))

    Then
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    before[1] == "work"
    before[2].lines.map(&:strip).sort == ["?? wip.txt", "M README.md"]
    snapshot(clone) == before
    (clone / "README.md").read == "edited by the operator\n"
  end

  test "over a real checkout, two nodes of one repo build at once, each in its own worktree, each ending in its own PR, neither worktree left" do
    Given "two ready nodes of the plan, a pass each"
    origin, clone = fixture
    passes = [ref(NODE), ref("d3mlabs/demo#13")].map do |node|
      pull_requests = RecordingNodePullRequests.new
      agent = ScriptedAgent.new(write: { "#{node.number}.txt" => "#{node.number}\n" })
      pass = real_node_pass(pull_requests: pull_requests, agent: agent, clone: clone)
      job = Dev::Plan::NodeJob.new(
        plan: ref(PLAN), node: node, bases: [], requester: OPERATOR, driver: DRIVER, dispatch_id: "20261219T091502Z-000#{node.number}", model: nil,
        driver_run: nil, run_url: nil, summary_path: nil,
      )
      [pass, job, agent, pull_requests]
    end

    When "both run concurrently"
    results = passes.map { |pass, job, _agent, _pull_requests| Thread.new { pass.call(job) } }.map(&:value)

    Then
    results.map(&:pull_request_url) == ["https://github.com/d3mlabs/demo/pull/41", "https://github.com/d3mlabs/demo/pull/41"]
    passes.map { |_pass, _job, agent, _pull_requests| agent.calls.fetch(0)[:cwd] } == [worktree_of(clone, 12).to_s, worktree_of(clone, 13).to_s]
    passes.map { |_pass, _job, _agent, pull_requests| pull_requests.writes.fetch(0)[1] } == [BRANCH, "ai/13-third"]
    git(origin, "ls-tree", "--name-only", BRANCH).include?("12.txt")
    git(origin, "ls-tree", "--name-only", "ai/13-third").include?("13.txt")
    !worktree_of(clone, 12).exist?
    !worktree_of(clone, 13).exist?
    git(clone, "worktree", "list").lines.size == 1
  end

  test "over a real checkout, a rework end to end with a conflicting base: the PR's branch rebased onto main — the agent's resolution turn over the marker, the rebase continued — then `dev up` and the fix-loop turn, the branch pushed back rebased and resolved with the agent's commit on top, no PR opened, the PR's body restamped, the worktree gone" do
    Given "a built node's branch on origin, two of dev's commits editing README.md; main edited the same line since"
    origin, clone = fixture
    commit_on(origin, BRANCH, "README.md", "the node's first take\n", "take one", as: DEV_AUTHOR)
    commit_on(origin, BRANCH, "README.md", "the node's second take\n", "take two", as: DEV_AUTHOR)
    commit_on(origin, "main", "README.md", "main moved on\n", "main moved")
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: [{ "README.md" => "main moved on, then the node's second take\n" }, { "fix.txt" => "fixed\n" }])
    before = snapshot(clone)

    When
    result = real_node_pass(store: rework_store, pull_requests: pull_requests, agent: agent, clone: clone).call(rework_job)

    Then "two agent turns in the worktree, `dev up` between them — after the markers were gone"
    agent.calls.size == 2
    agent.calls.map { |call| call[:cwd] }.uniq == [worktree_of(clone).to_s]
    agent.calls.fetch(0)[:prompt].include?("git stopped on 1 conflict; these paths carry conflict markers:\n- README.md")
    agent.calls.fetch(1)[:prompt].include?("rebased onto main — 1 conflict resolved in the turn before this one (README.md); the rebase is continued.")
    (@dir / "up.cwd").read.lines.map(&:chomp) == [worktree_of(clone.realpath).to_s]

    # origin's branch: main's commit, the two takes squashed to one under the first's message, the agent's commit on top
    git(origin, "log", "--format=%s", BRANCH).lines.map(&:strip) == ["dev plan build-node --rework: Second thing", "take one", "main moved", "one"]
    git(origin, "show", "#{BRANCH}:README.md") == "main moved on, then the node's second take"
    git(origin, "ls-tree", "--name-only", BRANCH).include?("fix.txt")
    git(origin, "log", "-1", "--format=%an|%b", BRANCH).strip == "dev|Requested by @JPDuchesne\nDriver @d3mlabs-buildhost"

    # no PR opened, its body restamped on main's head; the result names the rework; the clone untouched, the worktree gone
    pull_requests.writes.map(&:first) == [:update_body]
    Dev::Plan::BuildStamp.parse(pull_requests.writes.fetch(0)[2]).base == git(origin, "rev-parse", "main")
    result.pull_request_url == NODE_PR
    result.line.start_with?("{{v}} reworked #{NODE_PR} — rebased onto main — 1 conflict resolved (README.md); model acme-large-v2")
    !worktree_of(clone).exist?
    git(clone, "branch", "--list", BRANCH) == ""
    snapshot(clone) == before
  end

  test "over a real checkout, a rework whose rebase applies cleanly pushes the rebased branch under its lease even when the agent changed nothing" do
    Given
    origin, clone = fixture(branches: { BRANCH => "second.txt" }, as: DEV_AUTHOR)
    commit_on(origin, "main", "third.txt", "third\n", "main moved")
    agent = ScriptedAgent.new(write: {})

    When
    result = real_node_pass(store: rework_store, agent: agent, clone: clone).call(rework_job)

    Then
    agent.calls.size == 1
    git(origin, "log", "--format=%s", BRANCH).lines.map(&:strip) == ["second.txt", "main moved", "one"]
    result.line.start_with?("{{v}} reworked #{NODE_PR} — rebased onto main cleanly;")
    !worktree_of(clone).exist?
  end

  test "over a real checkout, a dispatched rework of a branch carrying a workflow: the rebased commit pushed without the workflow, which rides the pass's patch with the agent's own workflow change; the agent's fix committed; the branch never holding a workflow commit the App could not push" do
    Given "dev's commit on the branch adds a workflow and a lib file — pushed by an operator's --local pass; main moved since"
    origin, clone = fixture
    commit_on(origin, BRANCH, ".github/workflows/ci.yml", "on: push\n", "the node", as: DEV_AUTHOR)
    commit_on(origin, BRANCH, "lib.txt", "lib\n", "the node's lib", as: DEV_AUTHOR)
    commit_on(origin, "main", "third.txt", "third\n", "main moved")
    pull_requests = RecordingNodePullRequests.new
    issues = node_issues
    agent = ScriptedAgent.new(write: { "fix.txt" => "fixed\n", ".github/workflows/ci.yml" => "on: [push, pull_request]\n" })

    When
    result = real_node_pass(store: rework_store, issues: issues, pull_requests: pull_requests, agent: agent, clone: clone).call(dispatched_rework_job)

    Then "the agent saw the carried workflow uncommitted in its tree, and was told so"
    agent.calls.size == 1
    agent.calls.fetch(0)[:prompt].include?("do not revert them.\n- .github/workflows/ci.yml")

    # origin's branch: main's commit, the squashed rebased commit without the workflow, the agent's commit on top — no workflow anywhere
    git(origin, "log", "--format=%s", BRANCH).lines.map(&:strip) == ["dev plan build-node --rework: Second thing", "the node", "main moved", "one"]
    git(origin, "ls-tree", "-r", "--name-only", BRANCH).lines.map(&:strip).sort == %w[.gitignore README.md dev.yml fix.txt lib.txt third.txt]
    git(origin, "show", "--name-only", "--format=", "#{BRANCH}~1").lines.map(&:strip) == ["lib.txt"]

    # the patch is the workflow as the agent left it — the carried change under the agent's edit — and waits on the PR
    result.workflows_patch.files == [".github/workflows/ci.yml"]
    result.workflows_patch.diff.include?("+on: [push, pull_request]\n")
    issues.labels(ref("d3mlabs/demo#41")) == ["workflows-patch"]
    Dev::Plan::WorkflowsPatch.pointed_comment(pull_requests.writes.fetch(0)[2]) == "https://github.com/d3mlabs/demo/issues/12#issuecomment-1"
    Dev::Plan::WorkflowsPatch.in_comment(issues.comment_bodies.fetch(0)) == result.workflows_patch
    !worktree_of(clone).exist?
  end

  test "over a real checkout, a rework of a branch whose head a person pushed is refused before any mark, naming their commit; the branch is left as it is" do
    Given "dev's commit on the branch, then a person's on top"
    origin, clone = fixture(branches: { BRANCH => "second.txt" }, as: DEV_AUTHOR)
    commit_on(origin, BRANCH, "theirs.txt", "theirs\n", "taking over")
    taken = git(origin, "rev-parse", BRANCH)
    issues = node_issues
    agent = ScriptedAgent.new

    When
    real_node_pass(store: rework_store, issues: issues, agent: agent, clone: clone).call(dispatched_rework_job)

    Then
    error = raises(Dev::Plan::NodePass::BranchTakenError)
    error.message == "#{BRANCH} was taken: its head #{taken[0, 7]} is t <t@t>'s commit, not dev's — #{NODE_PR} is theirs to finish; a rework runs on a branch of dev's commits alone"
    issues.writes.empty?
    agent.calls.empty?
    git(origin, "rev-parse", BRANCH) == taken
    !worktree_of(clone).exist?
  end

  private

  # The operator's git identity the fixtures commit as, and dev's — the
  # author of every commit a pass makes on a node's branch.
  OPERATOR_AUTHOR = ["-c", "user.name=t", "-c", "user.email=t@t"].freeze
  DEV_AUTHOR = ["-c", "user.name=dev", "-c", "user.email=dev@d3mlabs"].freeze

  # Commit `content` to `file` on origin's `branch` — cut from main when
  # origin lacks it — through a clone of its own under the test's dir,
  # as the operator unless told.
  def commit_on(origin, branch, file, content, message, as: OPERATOR_AUTHOR)
    work = Pathname(Dir.mktmpdir("commit-on-", @dir))
    system("git", "clone", "-q", origin.to_s, work.to_s, exception: true)
    if git(origin, "branch", "--list", branch).empty?
      git(work, "checkout", "-q", "-b", branch, "origin/main")
    else
      git(work, "checkout", "-q", branch)
    end
    (work / file).dirname.mkpath
    (work / file).write(content)
    git(work, *as, "add", file)
    git(work, *as, "commit", "-q", "-m", message)
    git(work, "push", "-q", "origin", branch)
  end

  # The pass over a real checkout of `clone`, its `dev up` the fake dev
  # under the test's dir, its containers on a fake engine.
  def real_node_pass(store: self.store(blocker: :done), issues: node_issues, pull_requests: RecordingNodePullRequests.new,
    agent: ScriptedAgent.new(write: { "x" => "x\n" }), clone:)
    node_pass(
      store: store, issues: issues, pull_requests: pull_requests, agent: agent, ui: RecordingUi.new,
      checkout: Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone), repository_lock: repository_lock),
      toolchain: Dev::Plan::WorktreeToolchain.new(
        dev: [fake_dev.to_s], err: StringIO.new, containers: Dev::BuildContainer.new(engine: FakeContainerEngine.new, ui: RecordingUi.new),
      ),
    )
  end

  # The clone's repository lock, under the test's dir (dev#1368).
  def repository_lock
    Dev::Plan::RepositoryLock.new(locks: Dev::Plan::LockDir.new(dir: @dir / "repos"), owner_repo: REPO)
  end

  # Where the pass's worktree for the node lives under the clone.
  def worktree_of(clone, number = 12)
    clone / ".git" / "dev" / "worktrees" / number.to_s
  end

  # The clone as the operator left it: its HEAD, its branch and its status.
  def snapshot(clone)
    [git(clone, "rev-parse", "HEAD"), git(clone, "rev-parse", "--abbrev-ref", "HEAD"), git(clone, "status", "--porcelain")]
  end

  # A bare origin with `main` (README.md, a dev.yml declaring a Ruby,
  # dev's gitignore block as `dev up` leaves a real repo) and the given
  # branches, each one file ahead of main, committed `as` the operator
  # unless told; a clone of it on main. Both under the test's dir.
  def fixture(branches: {}, as: OPERATOR_AUTHOR)
    seed = @dir / "seed"
    seed.mkpath
    git(seed, "init", "-q", "-b", "main")
    (seed / "README.md").write("readme\n")
    (seed / "dev.yml").write(DEV_YML)
    Dev::Footprint::Gitignore.new.apply(seed)
    git(seed, *OPERATOR_AUTHOR, "add", "-A")
    git(seed, *OPERATOR_AUTHOR, "commit", "-q", "-m", "one")
    origin = @dir / "origin.git"
    system("git", "init", "-q", "--bare", "-b", "main", origin.to_s, exception: true)
    git(seed, "push", "-q", origin.to_s, "main")
    branches.each do |branch, file|
      git(seed, "checkout", "-q", "-b", branch, "main")
      (seed / file).write("#{file}\n")
      git(seed, *as, "add", file)
      git(seed, *as, "commit", "-q", "-m", file)
      git(seed, "push", "-q", origin.to_s, branch)
    end
    clone = @dir / "clone"
    system("git", "clone", "-q", origin.to_s, clone.to_s, exception: true)
    [origin, clone]
  end

  # A `dev` standing in for the pass's toolchain step, under the test's
  # dir: `up` records where it ran (`up.cwd`) and leaves a mark under
  # `.shadowenv.d/`, which dev's gitignore block covers. Anything else is refused.
  def fake_dev
    script = @dir / "dev"
    return script if script.exist?

    script.write(<<~SH)
      #!/bin/sh
      case "$1" in
        up) pwd -P >> "#{@dir}/up.cwd"; mkdir -p .shadowenv.d && touch .shadowenv.d/ready ;;
        *) echo "unexpected verb: $1"; exit 2 ;;
      esac
    SH
    script.chmod(0o755)
    script
  end

  def git(root, *args)
    Dev::Lifecycle::Git.new(root: root).capture(args).strip
  end
end
