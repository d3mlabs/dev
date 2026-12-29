# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/build_container"
require "dev/footprint"
require "dev/plan"
require "fileutils"
require "pathname"
require "support/fake_container_engine"
require "support/fake_node_checkout"
require "support/fake_plan_issues"
require "support/fake_plan_store"
require "support/plan_pull_requests"
require "support/recording_ui"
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
# the brief reads.
class RecordingNodePullRequests
  attr_reader :writes

  def initialize(open: {}, refuse_review: false)
    @open = open
    @refuse_review = refuse_review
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
      number: number, html_url: "https://github.com/#{owner_repo}/pull/#{number}", head: head, title: "PR", body: body, merged: false,
    )
  end
end

# An agent whose pass is a script over the tree it is handed: what it
# runs there first (the suite, as the brief asks), what it writes, what
# it says, how its turn ends — recording the prompt and the model rungs
# it was handed.
class ScriptedAgent < Dev::Agent::Accessor
  attr_reader :calls

  # @param suite [Array<String>, nil] a command to run in the cwd before
  #   writing, its success recorded on the call as `suite_passed`
  # @param during [Proc, nil] what happens elsewhere while the agent
  #   works — a base's PR merging, say
  def initialize(write: {}, text: "Done.", stop: "end_turn", model: "acme-large-v2", usage: nil, suite: nil, during: nil)
    super()
    @write = write
    @text = text
    @stop = stop
    @model = model
    @usage = usage
    @suite = suite
    @during = during
    @calls = []
  end

  def run_prompt(prompt, cwd:, model: nil, force: false, json: false, resume: nil, caller_model: nil, verb: RUN_VERB, out: $stdout, err: $stderr)
    call = { prompt: prompt, cwd: cwd, model: model, force: force, caller_model: caller_model, verb: verb }
    call[:suite_passed] = system(*@suite, chdir: cwd, out: File::NULL, err: File::NULL) if @suite
    @calls << call
    @during&.call
    @write.each do |path, content|
      file = Pathname(cwd) / path
      file.dirname.mkpath
      file.write(content)
    end
    Dev::Agent::RunResult.new(session_id: "s", stop_reason: @stop, text: @text, model: @model, resumes: [], usage: @usage)
  end
end

# Dev::Plan::NodePass end to end over the fakes above: the preflight
# refusals, the start comment, the worktree the pass works in, the agent
# pass, and the one terminal mark each outcome leaves. The checkout is
# `FakeNodeCheckout` over a plain directory (dev#1271) except where the
# verdict is a git fact — what the pushed branch carries, what a kept
# worktree holds, the `--binary` diff withheld — which keep the real
# `fixture`: a bare origin and a clone.
transform!(RSpock::AST::Transformation)
class Dev::Plan::NodePassTest < Minitest::Test
  REPO = "d3mlabs/demo"
  PLAN = "d3mlabs/demo#10"
  NODE = "d3mlabs/demo#12"
  RUN = "https://github.com/d3mlabs/demo/actions/runs/777"
  PR_A = "https://github.com/d3mlabs/demo/pull/11"
  # The project file a repo declaring a Ruby carries: `dev up` converges it.
  DEV_YML = "name: demo\nruby: \"3.4.1\"\ncommands:\n  test:\n    run: ruby -e 'exit 0'\n"

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

  BLOCKER_PR = PlanPullRequests.pull_request(url: PR_A, head: "ai/11-first")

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

  def job(bases: ["ai/11-first"], run_url: RUN, summary_path: nil, model: nil)
    Dev::Plan::NodeJob.new(
      plan: ref(PLAN), node: ref(NODE), bases: bases, requester: "JPDuchesne", dispatch_id: "20261219T091502Z-7f3a", model: model,
      driver_run: "https://github.com/d3mlabs/demo/actions/runs/700", run_url: run_url, summary_path: summary_path,
    )
  end

  # The pass over the checkout, its `dev up` the fake dev beside the
  # checkout's root, its containers on `engine`.
  def node_pass(store:, issues:, pull_requests:, agent:, checkout:, ui: RecordingUi.new, dev: fake_dev(checkout.root.dirname),
    engine: FakeContainerEngine.new, err: StringIO.new)
    Dev::Plan::NodePass.new(
      ui: ui, graph_reader: Dev::Plan::GraphReader.new(store: store), store: store, issues: issues, pull_requests: pull_requests,
      provenance: Dev::Plan::Provenance.new(issues: issues), checkout: checkout,
      toolchain: Dev::Plan::WorktreeToolchain.new(dev: [dev.to_s], err: StringIO.new, containers: Dev::BuildContainer.new(engine: engine, ui: ui)),
      agent: agent, err: err,
    )
  end

  # The real adapter over a clone `fixture` made.
  def real_checkout(clone)
    Dev::Plan::NodeCheckout.new(git: Dev::Lifecycle::Git.new(root: clone))
  end

  # Where the pass's worktree for the node lives under the checkout's root.
  def worktree_of(root, number = 12)
    root / ".git" / "dev" / "worktrees" / number.to_s
  end

  # The clone as the operator left it: its HEAD, its branch and its status.
  def snapshot(clone)
    [git(clone, "rev-parse", "HEAD"), git(clone, "rev-parse", "--abbrev-ref", "HEAD"), git(clone, "status", "--porcelain")]
  end

  test "a built outcome: the ⏳ comment first, a worktree stood on the base and made runnable, the brief handed to the agent there with the node's model as the caller's, the suite green in it, the commit pushed, the PR opened on the base with the stamp and the requester as reviewer, the ⏳ comment edited into ✅ Built with the PR, the worktree and its branch gone, the result line with model and usage, the job summary written; the clone never touched" do
    Given
    dir, origin, clone = fixture(branches: { "ai/11-first" => "first.txt" })
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(
      write: { "second.txt" => "second\n" }, usage: Dev::Agent::Usage.new(used: 53_000, size: 200_000), suite: [fake_dev(dir).to_s, "test"],
    )
    summary = dir / "summary.md"
    ui = RecordingUi.new
    before = snapshot(clone)

    When
    result = node_pass(store: store, issues: issues, pull_requests: pull_requests, agent: agent, checkout: real_checkout(clone), ui: ui)
      .call(job(summary_path: summary))

    Then "the ⏳ comment is the first GitHub write, and its edit into ✅ Built the only other one: one comment on the node, the terminal mark"
    issues.writes.map(&:first) == [:comment, :edit_comment]
    issues.start_comment.start_with?("> ⏳ Building – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n")
    issues.start_comment.include?("> 🗣️ Requested by `@JPDuchesne`")
    issues.comment_bodies == ["> ✅ Built – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n> https://github.com/d3mlabs/demo/pull/41"]

    # the agent ran in the node's worktree under the clone's common dir — where `dev up` had run first, so the suite passed there —
    # forced, under the build-node verb, the node's Model: as the caller's rung, the brief carrying the sections
    call = agent.calls.fetch(0)
    call[:cwd] == worktree_of(clone).to_s
    (dir / "up.cwd").read.lines.map(&:chomp) == [worktree_of(clone.realpath).to_s]
    call[:suite_passed]
    call[:force]
    call[:verb] == "build-node"
    call[:caller_model] == "acme-mini"
    call[:model].nil?
    call[:prompt].include?("NODE d3mlabs/demo#12: Second thing")
    call[:prompt].include?("<<<DEPENDENCY d3mlabs/demo#11: First>>>\nProvides:\n- `first` — the first thing\nPR: #{PR_A}\nSummary:\nSummary of #{PR_A}\nDiff:\ndiff of #{PR_A}")
    call[:prompt].include?("TL;DR:\nShort.\nKey decisions:\n#### Decision: one\n\nYes.")
    call[:prompt].include?("implement only this node:\n- First\n- Third\n")
    call[:prompt].include?("- ai/11-first")

    # the branch on origin carries the base's file and the agent's, committed as dev
    git(origin, "ls-tree", "--name-only", "ai/12-second-thing").lines.map(&:strip).sort == %w[.gitignore README.md dev.yml first.txt second.txt]
    git(origin, "log", "-1", "--format=%an|%s|%b", "ai/12-second-thing").strip == "dev|dev plan build-node: Second thing|Requested by @JPDuchesne"

    # the PR on the base, its body stamped with base sha, model and the parent's synced_at, the requester as reviewer
    open = pull_requests.writes.fetch(0)
    open[0..3] == [:open, "ai/12-second-thing", "ai/11-first", "Second thing"]
    stamp = Dev::Plan::BuildStamp.parse(open[4])
    stamp.node == ref(NODE)
    stamp.base == git(origin, "rev-parse", "ai/11-first")
    stamp.model == "acme-large-v2"
    stamp.parent_synced_at == "2026-12-19T09:15:02Z"
    open[4].include?("Requested by @JPDuchesne.\n\nCloses d3mlabs/demo#12")
    pull_requests.writes.fetch(1) == [:request_reviewers, 41, ["JPDuchesne"]]

    # the result and the summary
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    result.model == "acme-large-v2"
    result.line == "{{v}} opened https://github.com/d3mlabs/demo/pull/41 — model acme-large-v2, 53000/200000 tokens"
    ui.events.last.text == result.line
    summary.read.include?("- opened https://github.com/d3mlabs/demo/pull/41 — model acme-large-v2, 53000/200000 tokens\n- model: `acme-large-v2`\n")
    summary.read.include?("- parent `synced_at`: `2026-12-19T09:15:02Z`")

    # the worktree and its local branch are gone; the operator's clone is exactly as it was
    !worktree_of(clone).exist?
    git(clone, "worktree", "list").lines.size == 1
    git(clone, "branch", "--list", "ai/12-second-thing") == ""
    snapshot(clone) == before
    !(clone / "second.txt").exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # A pass runs for an hour; the base it stood on can merge meanwhile, and
  # GitHub deletes a merged PR's branch. A PR opened on that branch is a
  # 422 — and the pass's work, pushed, goes unpublished (dev#1181's first pass).
  test "a base merged and deleted while the agent worked: the PR opens on the default branch instead, the stamp keeps the sha the pass stood on, and the line says so" do
    Given "the blocker's branch on origin, deleted while the agent works"
    dir, checkout = fake_checkout(branches: { "ai/11-first" => "first.txt" })
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: { "second.txt" => "second\n" }, during: -> { checkout.origin_branches.delete("ai/11-first") })
    ui = RecordingUi.new

    When
    result = node_pass(store: store, issues: issues, pull_requests: pull_requests, agent: agent, checkout: checkout, ui: ui).call(job)

    Then "the PR targets main, its stamp the base sha the tree was built on"
    open = pull_requests.writes.fetch(0)
    open[0..3] == [:open, "ai/12-second-thing", "main", "Second thing"]
    Dev::Plan::BuildStamp.parse(open[4]).base == checkout.sha_of("ai/11-first")
    checkout.worktrees.fetch(0).base.stacked == ["ai/11-first"]
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    ui.events.map(&:text).include?("base ai/11-first is no longer on origin — merged while the pass ran; the PR opens on main instead.")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # `dev up` in the worktree stands a build container on it, keyed by the
  # worktree's path. It goes with the worktree — before it, while the path
  # still resolves to the tree the container was keyed on.
  test "the worktree's build container goes with the worktree" do
    Given "an engine with a container on the worktree"
    dir, checkout = fake_checkout(dev_yml: true)
    worktree = worktree_of(checkout.root.realpath)
    engine = FakeContainerEngine.new(capture_result: lambda { |args|
      next "" unless args.first == "ps" && args.include?("label=dev.workspace=#{Dev::BuildContainer.workspace_id(worktree)}")

      "dev-demo-linux-#{Dev::BuildContainer.workspace_id(worktree)}-abc\trunning\n"
    })
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })

    When
    node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new(write: { "x" => "x\n" }), checkout: checkout, engine: engine)
      .call(job(bases: []))

    Then "the container is removed, the worktree too"
    engine.runs.include?(["rm", "-f", "dev-demo-linux-#{Dev::BuildContainer.workspace_id(worktree)}-abc"])
    checkout.removed == ["ai/12-second-thing"]
    !worktree_of(checkout.root).exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # dev#1244: the pass's second end. The agent changed nothing and ended
  # its message on a `Complete:` line — the node's work exists already.
  test "a completion with no change: the node is closed as completed under a ➖ comment carrying the `Complete:` line's reason, the ⏳ comment edited into ✅ Closed as completed above it; no branch is pushed; the worktree is gone" do
    Given
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: {}, text: "I read the node against the tree.\n\nComplete: the second thing shipped in demo#11's PR.\n", model: nil)

    When
    result = node_pass(store: store(blocker: :done), issues: issues, pull_requests: pull_requests, agent: agent, checkout: checkout).call(job(bases: []))

    Then
    issues.writes.map(&:first) == [:comment, :comment, :close_completed, :edit_comment]
    issues.comment_bodies == [
      "> ✅ Closed as completed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a",
      "> ➖ No changes – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n\nthe second thing shipped in demo#11's PR.",
    ]
    issues.labels(ref(NODE)) == []
    pull_requests.writes.empty?
    checkout.worktrees.fetch(0).pushes.empty?
    !checkout.remote_has?("ai/12-second-thing")
    result.pull_request_url.nil?
    result.line == "{{v}} closed d3mlabs/demo#12 as completed — the second thing shipped in demo#11's PR.; model unreported by the provider, token usage not reported"
    !worktree_of(checkout.root).exist?
    checkout.removed == ["ai/12-second-thing"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # dev#1244: a pass with neither end. The agent changed nothing and stated
  # no completion — the work belonged elsewhere, or it stopped short — so
  # the node is not closed: it fails as any pass does, for a person to read.
  test "no change and no completion line — #{label} — is the failure, never a closure: ❌ with its reason, the `failed` label, the worktree kept, the node open" do
    Given
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: {}, text: text)
    ui = RecordingUi.new

    When
    node_pass(store: store(blocker: :done), issues: issues, pull_requests: pull_requests, agent: agent, checkout: checkout, ui: ui).call(job(bases: []))

    Then
    error = raises(Dev::Plan::NodePass::NoOutcomeError)
    error.message == "the agent changed nothing and stated no completion"
    issues.writes.map(&:first) == [:comment, :edit_comment, :add_labels]
    issues.comment_bodies == ["> ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n" \
      "> the agent changed nothing and stated no completion\n> worktree: #{worktree_of(checkout.root)}"]
    issues.labels(ref(NODE)) == ["failed"]
    pull_requests.writes.empty?
    !checkout.remote_has?("ai/12-second-thing")
    checkout.removed.empty?
    worktree_of(checkout.root).directory?
    ui.events.any? { |event| event.kind == :note && event.text == "worktree kept at #{worktree_of(checkout.root)} — `dev plan build-node` again replaces it." }

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                               | text
    "the work belongs elsewhere"        | "There is no code to change in this repository; the node's work belongs in ai-flow."
    "a silent agent"                    | ""
    "a completion with no reason"       | "Nothing to do.\nComplete:"
    "a completion not on the last line" | "Complete: it exists.\nOn reflection, I am not sure it does."
  end

  test "a repo without a dev.yml has no toolchain to set up: `dev up` is not run, the pass says so and goes on" do
    Given
    dir, checkout = fake_checkout(dev_yml: false)
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    ui = RecordingUi.new

    When
    result = node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new(write: { "x" => "x\n" }), checkout: checkout, ui: ui)
      .call(job(bases: []))

    Then
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    !(dir / "up.cwd").exist?
    ui.events.any? { |event| event.kind == :note && event.text == "#{worktree_of(checkout.root)} has no dev.yml — nothing to set up." }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a worktree whose `dev up` fails makes the pass refuse before the agent starts, the ❌ mark and the error naming the tree and what up said" do
    Given "a fake dev whose up fails"
    dir, checkout = fake_checkout(dev_yml: true)
    (dir / "up-fails").write("ruby 3.4.1 is not installed\n")
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    agent = ScriptedAgent.new(write: { "x" => "x\n" })

    When
    node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: agent, checkout: checkout).call(job(bases: []))

    Then
    error = raises(Dev::Plan::WorktreeToolchain::SetupFailedError)
    error.message.start_with?("`dev up` failed in #{worktree_of(checkout.root)} (exit 1) — the worktree cannot run the suite:\n")
    error.message.include?("ruby 3.4.1 is not installed")
    agent.calls.empty?
    issues.comment_bodies == ["> ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n" \
      "> `dev up` failed in #{worktree_of(checkout.root)} (exit 1) — the worktree cannot run the suite:\n> worktree: #{worktree_of(checkout.root)}"]
    worktree_of(checkout.root).directory?
    checkout.removed.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a second pass on a node whose branch already has an open PR refreshes that PR's body instead of opening another" do
    Given
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    pull_requests = RecordingNodePullRequests.new(open: { "ai/12-second-thing" => 39 })

    When
    result = node_pass(store: store(blocker: :done), issues: issues, pull_requests: pull_requests, agent: ScriptedAgent.new(write: { "x" => "x\n" }), checkout: checkout)
      .call(job(bases: []))

    Then
    checkout.worktrees.fetch(0).pushes == ["ai/12-second-thing"]
    pull_requests.writes.map(&:first) == [:update_body, :request_reviewers]
    pull_requests.writes.fetch(0)[1] == 39
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/39"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # dev#1181: a dispatched pass pushes as the App, which holds no
  # `workflows` permission. Its workflow changes travel as a patch in the
  # built comment, the PR labelled, and never in the pushed tree.
  test "under the App identity a pass that touches .github/workflows/** pushes the rest and leaves the workflow diff as a labelled patch: the commit holds the lib change alone, the comment the patch under its marker, the PR body the pointer, the label on the PR, the patch in the log" do
    Given "an agent that changes a workflow and a lib file"
    dir, origin, clone = fixture(branches: { "ai/11-first" => "first.txt" })
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: { ".github/workflows/ci.yml" => "on: push\n", "second.txt" => "second\n" })
    err = StringIO.new

    When
    result = node_pass(store: store, issues: issues, pull_requests: pull_requests, agent: agent, checkout: real_checkout(clone), err: err).call(job)

    Then "the tree the App pushed has no path under .github/workflows — the wall"
    tree = git(origin, "ls-tree", "-r", "--name-only", "ai/12-second-thing").lines.map(&:strip)
    tree.none? { |path| path.start_with?(".github/workflows/") }
    tree.include?("second.txt")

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
    err.string.include?("--- workflow patch withheld from the commit ---\ndiff --git a/.github/workflows/ci.yml")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the same pass under --local commits the workflow change with the rest and sets no label: the operator pushes as themselves" do
    Given
    dir, checkout = fake_checkout(branches: { "ai/11-first" => "first.txt" })
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: { ".github/workflows/ci.yml" => "on: push\n", "second.txt" => "second\n" })

    When
    result = node_pass(store: store, issues: issues, pull_requests: pull_requests, agent: agent, checkout: checkout).call(job(run_url: nil))

    Then "the one commit pushed carries the workflow with the rest"
    worktree = checkout.worktrees.fetch(0)
    worktree.commits.map(&:files) == [[".github/workflows/ci.yml", "second.txt"]]
    worktree.pushes == ["ai/12-second-thing"]
    issues.writes.map(&:first) == [:comment, :edit_comment]
    issues.labels(ref("d3mlabs/demo#41")) == []
    issues.comment_bodies.fetch(0) == "> ✅ Built – on JPDuchesne's machine · dispatch 20261219T091502Z-7f3a\n> https://github.com/d3mlabs/demo/pull/41"
    Dev::Plan::WorkflowsPatch.pointed_comment(pull_requests.writes.fetch(0)[4]).nil?
    result.workflows_patch.nil?
    result.line == "{{v}} opened https://github.com/d3mlabs/demo/pull/41 — model acme-large-v2, token usage not reported"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an App-identity pass whose only change is a workflow still opens its PR, on an empty commit, so the label and the patch have a PR to ride" do
    Given
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    agent = ScriptedAgent.new(write: { ".github/workflows/ci.yml" => "on: push\n" })

    When
    result = node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: agent, checkout: checkout).call(job(bases: []))

    Then "the commit pushed carries no file, allowed empty, under the pass's subject"
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    worktree = checkout.worktrees.fetch(0)
    commit = worktree.commits.fetch(0)
    commit.files == []
    commit.allow_empty
    commit.message.lines.fetch(0).chomp == "dev plan build-node: Second thing"
    worktree.pushes == ["ai/12-second-thing"]
    issues.labels(ref("d3mlabs/demo#41")) == ["workflows-patch"]
    result.workflows_patch.files == [".github/workflows/ci.yml"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a refresh pass that withholds no patch lifts a stale `workflows-patch` off the PR: this pass's head replaced the one the label was for" do
    Given
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    issues.seed_label(ref("d3mlabs/demo#39"), "workflows-patch")
    pull_requests = RecordingNodePullRequests.new(open: { "ai/12-second-thing" => 39 })

    When
    node_pass(store: store(blocker: :done), issues: issues, pull_requests: pull_requests, agent: ScriptedAgent.new(write: { "x" => "x\n" }), checkout: checkout)
      .call(job(bases: []))

    Then
    issues.writes.include?([:remove_label, "d3mlabs/demo#39", "workflows-patch"])
    issues.labels(ref("d3mlabs/demo#39")) == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a label write whose readback disagrees is the typed error — #{label}: the label is the fact dependents derive from" do
    Given
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" }, labels_stick: ["d3mlabs/demo#39"])
    issues.seed_label(ref("d3mlabs/demo#39"), "workflows-patch") if seeded
    pull_requests = RecordingNodePullRequests.new(open: { "ai/12-second-thing" => 39 })

    When
    error = assert_raises(Dev::Plan::NodePass::LabelError) do
      node_pass(store: store(blocker: :done), issues: issues, pull_requests: pull_requests, agent: ScriptedAgent.new(write: write), checkout: checkout)
        .call(job(bases: []))
    end

    Then
    error.message == "https://github.com/d3mlabs/demo/pull/39 #{message}"

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label | write | seeded | message
    "not added" | { ".github/workflows/ci.yml" => "on: push\n" } | false | "does not carry `workflows-patch` after the write"
    "not removed" | { "x" => "x\n" } | true | "still carries `workflows-patch` after the write"
  end

  test "a patch the comment cannot hold — past GitHub's 65,536 characters — is said to be in the job log, never truncated; the label is still set" do
    Given "a workflow larger than a comment"
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    huge = (1..3000).map { |i| "  - run: echo step-#{i}\n" }.join
    agent = ScriptedAgent.new(write: { ".github/workflows/big.yml" => "on: push\njobs:\n  big:\n    steps:\n#{huge}" })

    When
    result = node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: agent, checkout: checkout).call(job(bases: []))

    Then
    comment = issues.comment_bodies.fetch(0)
    comment.size < 65_536
    comment.lines.size == 3
    comment.lines.fetch(2).start_with?("> 🧩 Workflow patch – the changes under `.github/workflows/` (#{result.workflows_patch.diff.size} characters) exceed what a comment holds; the patch is in the job log")
    !comment.include?("<!-- dev-plan:workflows-patch -->")
    Dev::Plan::WorkflowsPatch.in_comment(comment).nil?
    issues.labels(ref("d3mlabs/demo#41")) == ["workflows-patch"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a review request GitHub refuses is noted, not fatal: the PR is the mark" do
    Given
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    ui = RecordingUi.new

    When
    result = node_pass(
      store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new(refuse_review: true),
      agent: ScriptedAgent.new(write: { "x" => "x\n" }), checkout: checkout, ui: ui,
    ).call(job(bases: []))

    Then
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    ui.events.any? { |event| event.kind == :note && event.text.include?("could not request @JPDuchesne's review") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a --local job derives its bases from the blockers' open PR heads, the job summary is skipped, the marks name the requester's machine and the start line the ref the operator typed" do
    Given
    dir, checkout = fake_checkout(branches: { "ai/11-first" => "first.txt" })
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    pull_requests = RecordingNodePullRequests.new
    agent = ScriptedAgent.new(write: { "x" => "x\n" })
    local = Dev::Plan::NodeJob.local(plan: ref(PLAN), node: ref(NODE), requester: "me", driver_ref: "demo#12", dispatch_id: "20261219T091502Z-0001")

    When
    node_pass(store: store, issues: issues, pull_requests: pull_requests, agent: agent, checkout: checkout).call(local)

    Then
    issues.start_comment.lines.map(&:chomp).take(2) == [
      "> ⏳ Building – on me's machine · dispatch 20261219T091502Z-0001",
      "> 🎮 Driven by `dev plan build demo#12 --local` on me's machine",
    ]
    issues.comment_bodies == ["> ✅ Built – on me's machine · dispatch 20261219T091502Z-0001\n> https://github.com/d3mlabs/demo/pull/41"]
    agent.calls.fetch(0)[:prompt].include?("- ai/11-first")
    checkout.prepared.fetch(0).bases == ["ai/11-first"]
    (worktree_of(checkout.root) / "first.txt").exist? == false
    pull_requests.writes.fetch(0)[2] == "ai/11-first"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failure after the start comment edits it into the one ❌ mark with the reason's first line and the kept worktree, labels the node `failed` beside it, notes the tree, and re-raises; the clone is untouched" do
    Given "an agent whose turn ends without completing, after editing"
    dir, _origin, clone = fixture
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    ui = RecordingUi.new
    before = snapshot(clone)

    When
    node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new(write: { "half.txt" => "half\n" }, stop: "refusal"), checkout: real_checkout(clone), ui: ui)
      .call(job(bases: []))

    Then
    error = raises(Dev::Plan::NodePass::AgentStoppedError)
    error.message.include?("refusal")
    issues.writes.map(&:first) == [:comment, :edit_comment, :add_labels]
    issues.writes.fetch(2) == [:add_labels, NODE, ["failed"]]
    issues.labels(ref(NODE)) == ["failed"]
    issues.comment_bodies == ["> ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n" \
      "> the agent stopped without completing (refusal)\n> worktree: #{worktree_of(clone)}"]
    ui.events.any? { |event| event.kind == :note && event.text == "worktree kept at #{worktree_of(clone)} — `dev plan build-node` again replaces it." }

    # the worktree stays, the agent's half-done edit in it on the node's branch; the clone is as it was
    (worktree_of(clone) / "half.txt").exist?
    git(worktree_of(clone), "rev-parse", "--abbrev-ref", "HEAD") == "ai/12-second-thing"
    snapshot(clone) == before

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#133: a node that is running again never reads failed. The label
  # is on GitHub alone here — set after the driver's read, as a hand or a
  # racing pass would — so the preflight, which reads the store, lets the
  # pass through and the ⏳ step finds it.
  test "the ⏳ step takes a `failed` label off the node, so a node running again never reads failed; a node without one gets no label write" do
    Given
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    issues.seed_label(ref(NODE), "failed") if labelled

    When
    node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new(write: { "x" => "x\n" }), checkout: checkout)
      .call(job(bases: []))

    Then
    issues.writes.map(&:first) == writes
    issues.labels(ref(NODE)) == []

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    labelled | writes
    true     | [:comment, :remove_label, :edit_comment]
    false    | [:comment, :edit_comment]
  end

  test "a `failed` label write whose readback disagrees is the typed error — #{label}: the label is what every surface derives from" do
    Given "a labels API whose writes change nothing"
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" }, labels_stick: [NODE])
    issues.seed_label(ref(NODE), "failed") if seeded

    When
    error = assert_raises(Dev::Plan::NodePass::LabelError) do
      node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new(write: { "x" => "x\n" }, stop: stop), checkout: checkout)
        .call(job(bases: []))
    end

    Then "the ❌ mark names the failure the pass ended on; a failure under the label write is its cause"
    error.message == "#{NODE} #{message}"
    error.cause.class == cause
    issues.comment_bodies.fetch(0).start_with?("> ❌ Failed – ")
    issues.comment_bodies.fetch(0).include?(reason)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label         | seeded | stop       | message                                   | cause                                  | reason
    "not added"   | false  | "refusal"  | "does not carry `failed` after the write" | Dev::Plan::NodePass::AgentStoppedError | "the agent stopped without completing (refusal)"
    "not removed" | true   | "end_turn" | "still carries `failed` after the write"  | NilClass                               | "still carries `failed` after the write"
  end

  test "a worktree git refuses to remove after the PR is open is noted, never a failure: the PR is the mark" do
    Given "a checkout whose worktree removals git refuses — the tree locked"
    dir, checkout = fake_checkout(refuse_remove: "working tree is locked")
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    ui = RecordingUi.new
    agent = ScriptedAgent.new(write: { "x" => "x\n" })

    When
    result = node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: agent, checkout: checkout, ui: ui)
      .call(job(bases: []))

    Then
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    issues.comment_bodies.size == 1
    ui.events.any? { |event| event.kind == :note && event.text.start_with?("{{x}} could not remove the worktree at #{worktree_of(checkout.root)}: ") }
    worktree_of(checkout.root).directory?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a checkout that is not a repository fails the pass after the start comment, the ❌ mark without a worktree line" do
    Given
    dir = Pathname(Dir.mktmpdir("node-pass-"))
    not_a_repo = dir / "clone"
    not_a_repo.mkpath
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })

    When
    node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new, checkout: real_checkout(not_a_repo)).call(job(bases: []))

    Then
    raises Dev::Lifecycle::Git::CommandFailedError
    issues.comment_bodies.size == 1
    issues.comment_bodies.fetch(0).start_with?("> ❌ Failed – ")
    !issues.comment_bodies.fetch(0).include?("worktree:")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failure before the worktree exists leaves a ❌ mark without a worktree line" do
    Given "GitHub cannot say the default branch"
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    issues.define_singleton_method(:default_branch) { |_repo| raise Dev::Plan::Issues::Error, "HTTP 500" }

    When
    node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new, checkout: checkout).call(job(bases: []))

    Then
    raises Dev::Plan::Issues::Error
    issues.comment_bodies == ["> ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n> HTTP 500"]
    checkout.prepared.empty?
    !worktree_of(checkout.root).exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the operator's tree is never inspected: a checkout with the operator mid-work in it builds the node all the same, from origin's tree, and is left as it was" do
    Given "the operator mid-work in the checkout"
    dir, checkout = fake_checkout
    (checkout.root / "README.md").write("edited by the operator\n")
    (checkout.root / "wip.txt").write("wip\n")
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })

    When
    result = node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new(write: { "x" => "x\n" }), checkout: checkout)
      .call(job(bases: []))

    Then "the commit holds the agent's file alone — the worktree was stood on origin, not on the operator's tree"
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    checkout.worktrees.fetch(0).commits.map(&:files) == [["x"]]
    (checkout.root / "README.md").read == "edited by the operator\n"
    (checkout.root / "wip.txt").read == "wip\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "re-dispatch of a node whose worktree a failed pass kept replaces it, noting so, and ends built with the worktree gone" do
    Given "a first pass that failed, its worktree left with half-done work"
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
    assert_raises(Dev::Plan::NodePass::AgentStoppedError) do
      node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new(write: { "half.txt" => "half\n" }, stop: "refusal"), checkout: checkout)
        .call(job(bases: []))
    end
    kept = worktree_of(checkout.root).directory? && (worktree_of(checkout.root) / "half.txt").exist?
    pull_requests = RecordingNodePullRequests.new
    ui = RecordingUi.new

    When "the node is dispatched again"
    result = node_pass(store: store(blocker: :done), issues: issues, pull_requests: pull_requests, agent: ScriptedAgent.new(write: { "whole.txt" => "whole\n" }), checkout: checkout, ui: ui)
      .call(job(bases: []))

    Then "the second worktree is stood afresh: its commit carries the whole file, none of the half-done one"
    kept
    ui.events.any? { |event| event.kind == :note && event.text == "replacing the worktree a previous pass left at #{worktree_of(checkout.root)}." }
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    checkout.prepared.size == 2
    checkout.worktrees.fetch(1).commits.map(&:files) == [["whole.txt"]]
    checkout.worktrees.fetch(1).pushes == ["ai/12-second-thing"]
    !worktree_of(checkout.root).exist?
    checkout.removed == ["ai/12-second-thing"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "two nodes of one repo build at once, each in its own worktree, each ending in its own PR, neither worktree left" do
    Given "two ready nodes of the plan, a pass each"
    dir, checkout = fake_checkout
    passes = [ref(NODE), ref("d3mlabs/demo#13")].map do |node|
      issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" })
      pull_requests = RecordingNodePullRequests.new
      agent = ScriptedAgent.new(write: { "#{node.number}.txt" => "#{node.number}\n" })
      pass = node_pass(store: store(blocker: :done), issues: issues, pull_requests: pull_requests, agent: agent, checkout: checkout)
      job = Dev::Plan::NodeJob.new(
        plan: ref(PLAN), node: node, bases: [], requester: "me", dispatch_id: "20261219T091502Z-000#{node.number}", model: nil,
        driver_run: nil, run_url: nil, summary_path: nil,
      )
      [pass, job, agent, pull_requests]
    end

    When "both run concurrently"
    results = passes.map { |pass, job, _agent, _pull_requests| Thread.new { pass.call(job) } }.map(&:value)

    Then
    results.map(&:pull_request_url) == ["https://github.com/d3mlabs/demo/pull/41", "https://github.com/d3mlabs/demo/pull/41"]
    passes.map { |_pass, _job, agent, _pull_requests| agent.calls.fetch(0)[:cwd] } == [worktree_of(checkout.root, 12).to_s, worktree_of(checkout.root, 13).to_s]
    passes.map { |_pass, _job, _agent, pull_requests| pull_requests.writes.fetch(0)[1] } == ["ai/12-second-thing", "ai/13-third"]
    checkout.worktrees.to_h { |worktree| [worktree.branch, worktree.commits.fetch(0).files] } == { "ai/12-second-thing" => ["12.txt"], "ai/13-third" => ["13.txt"] }
    checkout.origin_branches.sort == ["ai/12-second-thing", "ai/13-third", "main"]
    !worktree_of(checkout.root, 12).exist?
    !worktree_of(checkout.root, 13).exist?
    checkout.removed.sort == ["ai/12-second-thing", "ai/13-third"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a ⏳ comment gone by the end of a built pass (a 404 on the edit) gets the ✅ mark appended as a comment of its own, and the result line says so" do
    Given "GitHub answering the edit as it does for a deleted comment"
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" }, editable: false)
    ui = RecordingUi.new

    When
    result = node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new(write: { "x" => "x\n" }), checkout: checkout, ui: ui)
      .call(job(bases: []))

    Then
    issues.writes.map(&:first) == [:comment, :comment]
    issues.comment_bodies.fetch(1) == "> ✅ Built – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a\n> https://github.com/d3mlabs/demo/pull/41"
    result.line == "{{v}} opened https://github.com/d3mlabs/demo/pull/41 — model acme-large-v2, token usage not reported; " \
      "the ⏳ comment could not be edited, so the mark is a new comment"
    ui.events.any? { |event| event.kind == :note && event.text.start_with?("{{x}} could not edit the ⏳ comment on d3mlabs/demo#12 (") }
    ui.events.last.text == result.line
    !worktree_of(checkout.root).exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a ⏳ comment gone by a failed pass's end gets the ❌ mark appended; a mark GitHub refuses altogether is noted and does not hide the pass's own failure" do
    Given "GitHub answering the edit as it does for a deleted comment, and refusing every comment after the first"
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new(permissions: { ["maintainer", REPO] => "write" }, editable: false, comments_allowed: 1)
    ui = RecordingUi.new

    When
    node_pass(store: store(blocker: :done), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: ScriptedAgent.new(stop: "refusal"), checkout: checkout, ui: ui)
      .call(job(bases: []))

    Then "the label is still written: the comment is the reason, the label the state"
    raises Dev::Plan::NodePass::AgentStoppedError
    issues.writes.map(&:first) == [:comment, :add_labels]
    issues.labels(ref(NODE)) == ["failed"]
    issues.comment_bodies.size == 1
    ui.events.any? { |event| event.kind == :note && event.text.include?("could not edit the ⏳ comment on d3mlabs/demo#12") }
    ui.events.any? { |event| event.kind == :note && event.text.include?("could not leave the mark on d3mlabs/demo#12") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a preflight refusal — #{label} — raises before any GitHub write" do
    Given
    dir, checkout = fake_checkout
    issues = RecordingNodeIssues.new
    agent = ScriptedAgent.new

    When
    node_pass(store: plan_store(label), issues: issues, pull_requests: RecordingNodePullRequests.new, agent: agent, checkout: checkout).call(job)

    Then
    error = raises(error_class)
    error.message.include?(words)
    issues.writes.empty?
    agent.calls.empty?
    checkout.prepared.empty?

    Cleanup
    FileUtils.rm_rf(dir)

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
    dir, checkout = fake_checkout
    leaf = FakePlanStore.new.add("d3mlabs/demo#7", title: "A bug", body: "# A bug\n\nFix it.\n")
    issues = RecordingNodeIssues.new
    agent = ScriptedAgent.new(write: { "fix.txt" => "fixed\n" })
    leaf_job = Dev::Plan::NodeJob.new(
      plan: ref("d3mlabs/demo#7"), node: ref("d3mlabs/demo#7"), bases: [], requester: "me", dispatch_id: "20261219T091502Z-0001", model: nil,
      driver_run: nil, run_url: nil, summary_path: nil,
    )

    When
    result = node_pass(store: leaf, issues: issues, pull_requests: RecordingNodePullRequests.new, agent: agent, checkout: checkout).call(leaf_job)

    Then
    result.pull_request_url == "https://github.com/d3mlabs/demo/pull/41"
    agent.calls.fetch(0)[:prompt].include?("BACKGROUND — none: this node is a plan of its own.")
    agent.calls.fetch(0)[:prompt].include?("implement only this node:\n(none)")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  private

  # The fake checkout over a plain directory under a temp dir: origin
  # holds `main` (README.md and, when asked, the dev.yml declaring a
  # Ruby — `dev up` then runs in the worktree) and the given branches,
  # each one file ahead of main. The fake's refusals pass through.
  def fake_checkout(branches: {}, dev_yml: false, **refusals)
    dir = Pathname(Dir.mktmpdir("node-pass-"))
    root = dir / "clone"
    root.mkpath
    main = { "README.md" => "readme\n" }
    main["dev.yml"] = DEV_YML if dev_yml
    files = { "main" => main }.merge(branches.transform_values { |file| { file => "#{file}\n" } })
    [dir, FakeNodeCheckout.new(root: root, origin_branches: ["main", *branches.keys], files: files, **refusals)]
  end

  # A bare origin with `main` (README.md and, by default, a dev.yml
  # declaring a Ruby, dev's gitignore block as `dev up` leaves a real
  # repo) and the given branches, each one file ahead of main; a clone of
  # it on main.
  def fixture(branches: {}, dev_yml: true)
    dir = Pathname(Dir.mktmpdir("node-pass-"))
    seed = dir / "seed"
    seed.mkpath
    git(seed, "init", "-q", "-b", "main")
    (seed / "README.md").write("readme\n")
    if dev_yml
      (seed / "dev.yml").write(DEV_YML)
      Dev::Footprint::Gitignore.new.apply(seed)
    end
    git(seed, "-c", "user.name=t", "-c", "user.email=t@t", "add", "-A")
    git(seed, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "one")
    origin = dir / "origin.git"
    system("git", "init", "-q", "--bare", "-b", "main", origin.to_s, exception: true)
    git(seed, "push", "-q", origin.to_s, "main")
    branches.each do |branch, file|
      git(seed, "checkout", "-q", "-b", branch, "main")
      (seed / file).write("#{file}\n")
      git(seed, "-c", "user.name=t", "-c", "user.email=t@t", "add", file)
      git(seed, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", file)
      git(seed, "push", "-q", origin.to_s, branch)
    end
    clone = dir / "clone"
    system("git", "clone", "-q", origin.to_s, clone.to_s, exception: true)
    [dir, origin, clone]
  end

  # A `dev` standing in for the pass's toolchain step, under `dir`: `up`
  # records where it ran (`up.cwd`) and leaves the tree runnable — a mark
  # under `.shadowenv.d/`, which dev's gitignore block covers — unless
  # `up-fails` exists, in which case it prints that file and exits 1;
  # `test` passes only where `up` has run. Anything else is refused.
  def fake_dev(dir)
    script = dir / "dev"
    return script if script.exist?

    script.write(<<~SH)
      #!/bin/sh
      case "$1" in
        up)
          pwd -P >> "#{dir}/up.cwd"
          if [ -f "#{dir}/up-fails" ]; then cat "#{dir}/up-fails"; exit 1; fi
          mkdir -p .shadowenv.d && touch .shadowenv.d/ready ;;
        test)
          [ -f .shadowenv.d/ready ] || { echo "no toolchain here"; exit 1; } ;;
        *)
          echo "unexpected verb: $1"; exit 2 ;;
      esac
    SH
    script.chmod(0o755)
    script
  end

  def git(root, *args)
    Dev::Lifecycle::Git.new(root: root).capture(args).strip
  end
end
