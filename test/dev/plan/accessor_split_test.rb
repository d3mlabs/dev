# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "json"
require "pathname"
require "stringio"
require "tmpdir"
require "support/fake_plan_issues"
require "support/fake_plan_store"
require "support/plan_pull_requests"
require "support/recording_ui"

# The GitHub Issues API as the split writes it, mirrored into a
# FakePlanStore so the graph reads back what the writes left: a created
# issue is a node, an added sub-issue its parent, a blocked_by an edge,
# labels and assignees its marks. The one network boundary, faked whole;
# the slice the split does not write answers from the whole-port fake.
class MirroringPlanIssues < FakePlanIssues
  attr_reader :store, :reorders, :creates, :updates

  def initialize(store)
    super()
    @store = store
    @facts = {}
    @next_number = 100
    @clock = 0
    @reorders = []
    @creates = []
    @updates = []
  end

  # An issue that exists before the split, in the store and here.
  def seed(ref_text, title:, body:, parent: nil, blocked_by: [], labels: [], assignees: [], closure: nil, pull_request: nil,
    updated_at: "2026-12-19T09:00:00Z")
    ref = parse(ref_text)
    @facts[ref] = {
      title: title, body: body, parent: parent && parse(parent), blocked_by: blocked_by.map { |text| parse(text) },
      labels: labels, assignees: assignees, closure: closure, pull_request: pull_request, updated_at: updated_at,
    }
    mirror(ref)
    self
  end

  # A GitHub-side edit of the body, bumping updated_at.
  def edit_remotely(ref_text, body:)
    ref = parse(ref_text)
    @facts.fetch(ref)[:body] = body
    @facts.fetch(ref)[:updated_at] = tick
    mirror(ref)
  end

  def create(owner_repo, title:, body:)
    @next_number += 1
    ref = Dev::Plan::IssueRef.new(owner_repo: owner_repo, number: @next_number)
    @facts[ref] = {
      title: title, body: body, parent: nil, blocked_by: [], labels: [], assignees: [], closure: nil, pull_request: nil,
      updated_at: tick,
    }
    @creates << ref
    mirror(ref)
    issue(ref)
  end

  def get(owner_repo, number)
    issue(Dev::Plan::IssueRef.new(owner_repo: owner_repo, number: number))
  end

  def update(owner_repo, number, body:, title: nil)
    ref = Dev::Plan::IssueRef.new(owner_repo: owner_repo, number: number)
    facts = @facts.fetch(ref)
    facts[:body] = body
    facts[:title] = title if title
    facts[:updated_at] = tick
    @updates << ref
    mirror(ref)
    issue(ref)
  end

  def add_sub_issue(parent, sub_issue_id:)
    ref = @facts.keys.find { |candidate| id_of(candidate) == sub_issue_id }
    @facts.fetch(ref)[:parent] = parent
    mirror(ref)
  end

  def add_blocked_by(issue, blocker)
    @facts.fetch(issue)[:blocked_by] << blocker
    mirror(issue)
  end

  def add_labels(ref, names)
    @facts.fetch(ref)[:labels] |= names
    mirror(ref)
    @facts.fetch(ref)[:labels].dup
  end

  # Make assignment fail, as gh does for a login that is not a collaborator.
  def refuse_assign!
    @refuse_assign = true
  end

  def assign(ref, logins)
    raise Dev::Plan::Issues::Error, "gh api repos/#{ref.owner_repo}/issues/#{ref.number}/assignees failed: HTTP 422" if @refuse_assign

    @facts.fetch(ref)[:assignees] |= logins
    mirror(ref)
    @facts.fetch(ref)[:assignees].dup
  end

  def reorder_sub_issues(parent, refs)
    @reorders << [parent, refs]
  end

  def body_of(ref_text)
    @facts.fetch(parse(ref_text))[:body]
  end

  private

  def parse(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/demo")
  end

  def id_of(ref)
    1000 + ref.number
  end

  def issue(ref)
    facts = @facts.fetch(ref)
    Dev::Plan::Issues::Issue.new(
      id: id_of(ref), number: ref.number, title: facts[:title], body: facts[:body], updated_at: facts[:updated_at],
      html_url: ref.url,
    )
  end

  def mirror(ref)
    facts = @facts.fetch(ref)
    @store.add(
      ref.to_s, title: facts[:title], body: facts[:body], parent: facts[:parent]&.to_s,
      blocked_by: facts[:blocked_by].map(&:to_s), labels: facts[:labels], assignees: facts[:assignees],
      closure: facts[:closure], pull_request: facts[:pull_request], updated_at: facts[:updated_at],
    )
  end

  def tick
    @clock += 1
    format("2026-12-20T00:00:%02dZ", @clock)
  end
end unless defined?(MirroringPlanIssues)

# An agent answering each pass from a script of texts, recording the prompts.
class SplitScriptedAgent < Dev::Agent::Accessor
  attr_reader :calls

  def initialize(*texts, stop: "end_turn")
    super()
    @texts = texts
    @stop = stop
    @calls = []
  end

  def run_prompt(prompt, cwd:, model: nil, force: false, json: false, resume: nil, caller_model: nil, verb: RUN_VERB, out: $stdout, err: $stderr)
    @calls << { prompt: prompt, cwd: cwd, model: model, force: force, verb: verb, out: out }
    text = @texts.size > 1 ? @texts.shift : @texts.fetch(0)
    Dev::Agent::RunResult.new(session_id: "s", stop_reason: @stop, text: text, model: "acme-large-v2", resumes: [], usage: nil)
  end
end unless defined?(SplitScriptedAgent)

class SplitFakeSettings
  def plans_repo
    "d3mlabs/plans"
  end

  def default_org
    "d3mlabs"
  end
end unless defined?(SplitFakeSettings)

class SplitNoopHostService < Dev::HostService
  def initialize; end
  def sync_skills(project_root: nil); end
  def sync_learnings(project_root: nil); end
end unless defined?(SplitNoopHostService)

# `dev plan split` end to end over the fakes above and a real workspace:
# the stage under `--dry`, the apply, the re-run's reconciliation, and
# each refusal.
transform!(RSpock::AST::Transformation)
class Dev::Plan::AccessorSplitTest < Minitest::Test
  REPO = "d3mlabs/demo"
  PLAN = "#{REPO}#1".freeze

  def root_body(champion: "Champion: @jp", amends: "")
    <<~MARKDOWN
      # Plan

      ## Problem / Opportunity

      Nothing splits.

      ## Success criteria

      - two nodes exist

      ## Team

      #{champion}

      ## Tech design

      ### TL;DR

      Two nodes.

      ### Scope

      #### In

      All of it.

      #### Out

      Nothing.

      #### Provides

      - `thing` — the thing
      - `verb` — the verb

      #### Consumes

      Nothing
      #{amends}
      ### Key decisions

      #### Decision: one

      Because.
    MARKDOWN
  end

  # Base, then Dependent (manual) on it, Base naming Dependent as near.
  def two_node_proposal(amends: nil, second: {})
    data = { "nodes" => [
      { "title" => "Base", "goal" => "Why.", "success_criteria" => ["works"], "in" => "Base.", "out" => "Rest.", "near" => [1],
        "provides" => [{ "name" => "thing", "text" => "the thing" }] },
      { "title" => "Dependent", "manual" => true, "goal" => "Why.", "success_criteria" => ["run `dev x`"], "in" => "Dep.",
        "out" => "Rest.", "provides" => [{ "name" => "verb", "text" => "the verb" }],
        "consumes" => [{ "name" => "thing", "from" => 0 }] }.merge(second),
    ] }
    data["amends"] = amends if amends
    JSON.generate(data)
  end

  def build_env(dir, agent, ui: RecordingUi.new, body: root_body)
    project = File.join(dir, "repo")
    FileUtils.mkdir_p(project)
    system("git", "init", "-q", project, exception: true)
    system("git", "-C", project, "remote", "add", "origin", "git@github.com:#{REPO}.git", exception: true)
    store = FakePlanStore.new
    issues = MirroringPlanIssues.new(store).seed(PLAN, title: "Plan", body: body)
    accessor = Dev::Plan::Accessor.new(
      project_root: Pathname.new(project), ui: ui, issues: issues, settings: SplitFakeSettings.new,
      merge_base: Dev::Plan::MergeBase.new(state_dir: File.join(dir, "state")), host_service: SplitNoopHostService.new,
      store: store, agent: agent, build_records: Dev::Plan::BuildRecords.new(root: Pathname.new(dir) / "plan-builds"),
    )
    [accessor, issues, Pathname.new(project) / ".cursor" / "plans"]
  end

  def notes(ui)
    ui.events.select { |event| event.kind == :note }.map(&:text)
  end

  test "--dry proposes with the agent and stages one templated draft per node, creating nothing" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    agent = SplitScriptedAgent.new(two_node_proposal)
    accessor, issues, plans_dir = build_env(dir, agent, ui: ui)
    err = StringIO.new

    When
    accessor.split("1", dry: true, model: "acme-mini", err: err)

    Then "the agent ran once on the plan's body, under the split verb, in the checkout, streaming to err"
    agent.calls.size == 1
    agent.calls.fetch(0)[:prompt].include?("PLAN d3mlabs/demo#1: Plan")
    agent.calls.fetch(0)[:prompt].include?("Nothing splits.")
    [agent.calls.fetch(0)[:verb], agent.calls.fetch(0)[:model], agent.calls.fetch(0)[:force]] == ["split", "acme-mini", true]
    agent.calls.fetch(0)[:cwd] == (plans_dir.parent.parent).to_s
    agent.calls.fetch(0)[:out].equal?(err)

    stage = plans_dir / "split" / "gh-1"
    stage.children.map { |path| path.basename.to_s }.sort == ["00-base.plan.md", "01-dependent.plan.md"]
    base = (stage / "00-base.plan.md").read
    base.include?("Repo: d3mlabs/demo\n")
    base.include?("#### Out\n\nRest.\n- [d3mlabs/demo#?](01-dependent.plan.md) — Dependent\n")
    dependent = (stage / "01-dependent.plan.md").read
    dependent.include?("Manual: yes\n")
    dependent.include?("- `thing` — [d3mlabs/demo#?](00-base.plan.md)\n")
    Dev::Plan::Body.parse(dependent, owner_repo: REPO).templated?
    issues.creates == []
    issues.reorders == []
    notes(ui).include?("create — Base: #{stage / "00-base.plan.md"}")
    notes(ui).include?("create — Dependent (manual): #{stage / "01-dependent.plan.md"}")
    notes(ui).last == "{{v}} staged 2 drafts in #{stage}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "split applies a staged split without proposing again: nodes created blockers first, placed, marked, ordered, checked" do
    Given "a staged split"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    agent = SplitScriptedAgent.new(two_node_proposal)
    accessor, issues, plans_dir = build_env(dir, agent, ui: ui)
    accessor.split("1", dry: true, err: StringIO.new)
    store = issues.store

    When
    accessor.split("1", err: StringIO.new)

    Then "no second agent pass; Base then Dependent; the stage is gone and each node has a linked plan file"
    agent.calls.size == 1
    issues.creates.map(&:number) == [101, 102]
    !(plans_dir / "split" / "gh-1").exist?
    (plans_dir / "gh-101-base.plan.md").read.start_with?("<!-- ai-flow\nissue: d3mlabs/demo#101\n")
    (plans_dir / "gh-102-dependent.plan.md").exist?

    base, dependent = store.fetch(Dev::Plan::IssueRef.parse(PLAN, default_repo: REPO)).nodes
    [base.title, dependent.title] == ["Base", "Dependent"]
    [base.parent.to_s, dependent.parent.to_s] == [PLAN, PLAN]
    dependent.blocked_by == [base.ref]
    dependent.body.consumes.map(&:refs) == [[base.ref]]
    [dependent.labels, dependent.assignees] == [["manual"], ["jp"]]
    [base.labels, base.assignees] == [[], []]
    !base.body.text.include?("Repo:")
    !dependent.body.text.include?("Manual:")
    base.body.text.include?("- demo#102 — Dependent\n")
    !base.body.text.include?("#?")
    (plans_dir / "gh-101-base.plan.md").read.include?("- demo#102 — Dependent\n")
    issues.reorders == [[base.parent, [base.ref, dependent.ref]]]
    notes(ui).include?("{{v}} created d3mlabs/demo#102 — Dependent (https://github.com/d3mlabs/demo/issues/102) — sub-issue of d3mlabs/demo#1 — blocked by d3mlabs/demo#101 — manual, assigned to @jp")
    notes(ui).include?("{{v}} d3mlabs/demo#1 lists 2 nodes: d3mlabs/demo#101, d3mlabs/demo#102")
    notes(ui).include?("applying the staged split in #{plans_dir / "split" / "gh-1"} — `--dry` proposes afresh")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the applied plan passes graph --check" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, _issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal))

    When "splitting in one run, then checking"
    accessor.split("1", err: StringIO.new)
    accessor.graph("1", check: true)

    Then
    true

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a re-run keeps a node whose anchors the plan still has, rewrites one resting on an anchor the plan lost, and reports a stale one" do
    Given "Base intact, Dependent on a gone anchor, Old not in the proposal"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    agent = SplitScriptedAgent.new(two_node_proposal)
    accessor, issues, plans_dir = build_env(dir, agent, ui: ui)
    plan_url = "https://github.com/#{REPO}/issues/1"
    issues.seed(
      "#{REPO}#10", title: "Base", parent: PLAN,
      body: FakePlanStore.templated_body(title: "Base", extra: "Rests on [TL;DR](#{plan_url}#tldr)."),
    )
    issues.seed(
      "#{REPO}#11", title: "Dependent", parent: PLAN, blocked_by: ["#{REPO}#10"], labels: ["manual"], assignees: ["al"],
      body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — old"], consumes: ["`thing` — #10"],
        extra: "Rests on [Rollout](#{plan_url}#rollout)."),
      updated_at: "2026-12-19T10:00:00Z",
    )
    issues.seed("#{REPO}#12", title: "Old", parent: PLAN, body: FakePlanStore.templated_body(title: "Old", provides: ["`thing` — dup"]))

    When
    accessor.split("1", dry: true, err: StringIO.new)
    staged = (plans_dir / "split" / "gh-1").children.map { |path| path.basename.to_s }.sort
    draft = (plans_dir / "split" / "gh-1" / "01-dependent.plan.md").read
    accessor.split("1", err: StringIO.new)

    Then "one draft, for the rewrite, carrying the node and its instant; kept Base untouched; the rewrite's Consumes names #10"
    staged == ["01-dependent.plan.md"]
    draft.include?("Node: d3mlabs/demo#11 @ 2026-12-19T10:00:00Z\n")
    draft.include?("- `thing` — demo#10\n")
    notes(ui).include?("kept d3mlabs/demo#10 — Base")
    notes(ui).include?("rewrite d3mlabs/demo#11 — Dependent (manual): #{plans_dir / "split" / "gh-1" / "01-dependent.plan.md"}")
    notes(ui).include?("d3mlabs/demo#12 — Old is not in the proposal; close it by hand if it is stale")
    issues.creates == []
    issues.updates.map(&:number) == [11]
    issues.body_of("#{REPO}#11").include?("- `verb` — the verb\n")
    !issues.body_of("#{REPO}#11").include?("Node:")
    (plans_dir / "gh-11-dependent.plan.md").read.include?("- `verb` — the verb\n")
    issues.reorders.size == 1
    issues.reorders.fetch(0).fetch(1).map(&:number) == [10, 12, 11]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a rewrite adds the blocked_by edges its Consumes ride and lacked, and keeps the ones it had" do
    Given "Dependent to be rewritten, consuming `thing` from Base with no edge to it, blocked on an unrelated issue"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    accessor, issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), ui: ui)
    issues.seed("#{REPO}#7", title: "Elsewhere", body: "# Elsewhere\n\nAn issue outside the plan.\n")
    issues.seed("#{REPO}#10", title: "Base", parent: PLAN, body: FakePlanStore.templated_body(title: "Base"))
    issues.seed("#{REPO}#11", title: "Dependent", parent: PLAN, blocked_by: ["#{REPO}#7"],
      body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — v"], consumes: ["`thing` — #10"],
        extra: "Rests on [Rollout](https://github.com/#{REPO}/issues/1#rollout)."))

    When
    accessor.split("1", dry: true, err: StringIO.new)
    accessor.split("1", err: StringIO.new)

    Then "the rewrite is blocked by Base as well, the unrelated edge kept, the check clean, the note naming the edge"
    dependent = issues.store.fetch(Dev::Plan::IssueRef.parse(PLAN, default_repo: REPO)).nodes.find { |node| node.title == "Dependent" }
    T.must(dependent).blocked_by.map(&:to_s).sort == ["#{REPO}#10", "#{REPO}#7"]
    notes(ui).include?("{{v}} rewrote d3mlabs/demo#11 — Dependent — blocked by d3mlabs/demo#10")
    issues.updates.map(&:number) == [11]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a kept node whose proposal names a Consumes entry it lacks is staged as its own body plus the entry, and the apply adds the edge" do
    Given "Base and Dependent both intact; Dependent consumes nothing and has no edge, the proposal has it consume `thing` from Base"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    accessor, issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), ui: ui)
    issues.seed("#{REPO}#7", title: "Elsewhere", body: "# Elsewhere\n\nAn issue outside the plan.\n")
    issues.seed("#{REPO}#10", title: "Base", parent: PLAN, body: FakePlanStore.templated_body(title: "Base"))
    issues.seed("#{REPO}#11", title: "Dependent", parent: PLAN, blocked_by: ["#{REPO}#7"], labels: ["manual"], assignees: ["al"],
      body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — the author's words"],
        extra: "The author's design paragraph."),
      updated_at: "2026-12-19T10:00:00Z")

    When
    accessor.split("1", dry: true, err: StringIO.new)
    stage = plans_dir / "split" / "gh-1"
    staged = stage.children.map { |path| path.basename.to_s }.sort
    draft = (stage / "01-dependent.plan.md").read
    accessor.split("1", err: StringIO.new)

    Then "one draft: Dependent's own body under the node's facts and `Kept: yes`, the entry in the empty section; " \
      "the apply: the edge to Base added, the unrelated one kept, the prose and marks as they were, the facts gone"
    staged == ["01-dependent.plan.md"]
    draft.start_with?("# Dependent\n\nRepo: d3mlabs/demo\nNode: d3mlabs/demo#11 @ 2026-12-19T10:00:00Z\nKept: yes\n\n## Problem / Opportunity\n")
    draft.include?("- `verb` — the author's words\n")
    draft.include?("#### Consumes\n\n- `thing` — demo#10\n\nThe author's design paragraph.\n")
    notes(ui).include?("kept d3mlabs/demo#10 — Base")
    notes(ui).include?("kept d3mlabs/demo#11 — Dependent — Consumes gains `thing`: #{stage / "01-dependent.plan.md"}")
    dependent = issues.store.fetch(Dev::Plan::IssueRef.parse(PLAN, default_repo: REPO)).nodes.find { |node| node.title == "Dependent" }
    T.must(dependent).blocked_by.map(&:to_s).sort == ["#{REPO}#10", "#{REPO}#7"]
    [T.must(dependent).labels, T.must(dependent).assignees] == [["manual"], ["al"]]
    issues.creates == []
    issues.updates.map(&:number) == [11]
    body = issues.body_of("#{REPO}#11")
    body.include?("- `verb` — the author's words\n")
    body.include?("#### Consumes\n\n- `thing` — demo#10\n\nThe author's design paragraph.\n")
    !body.include?("Kept:")
    !body.include?("Node:")
    (plans_dir / "gh-11-dependent.plan.md").read.include?("- `thing` — demo#10\n")
    notes(ui).include?("{{v}} extended d3mlabs/demo#11's Consumes — Dependent — blocked by d3mlabs/demo#10")
    !(stage).exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a kept node whose Consumes already carry the proposal's entries stages nothing, as before" do
    Given "Dependent already consuming `thing` from Base, with the edge"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    accessor, issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), ui: ui)
    issues.seed("#{REPO}#10", title: "Base", parent: PLAN, body: FakePlanStore.templated_body(title: "Base"))
    issues.seed("#{REPO}#11", title: "Dependent", parent: PLAN, blocked_by: ["#{REPO}#10"],
      body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — v"], consumes: ["`thing` — #10"]))

    When
    accessor.split("1", dry: true, err: StringIO.new)

    Then
    !(plans_dir / "split" / "gh-1").exist?
    notes(ui).include?("kept d3mlabs/demo#11 — Dependent")
    notes(ui).last == "{{v}} staged 0 drafts in #{plans_dir / "split" / "gh-1"}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a kept node with a PR is not extended: the report names the Consumes entry it did not gain" do
    Given "Dependent with a PR, consuming nothing, the proposal having it consume `thing`"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    accessor, issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), ui: ui)
    pull_request = PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/3", head: "ai/11-dependent")
    issues.seed("#{REPO}#10", title: "Base", parent: PLAN, body: FakePlanStore.templated_body(title: "Base"))
    issues.seed("#{REPO}#11", title: "Dependent", parent: PLAN, pull_request: pull_request,
      body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — v"]))

    When
    accessor.split("1", dry: true, err: StringIO.new)

    Then
    !(plans_dir / "split" / "gh-1").exist?
    notes(ui).include?("kept d3mlabs/demo#11 — Dependent — the proposal adds Consumes `thing`, not applied: it has a PR")
    issues.updates == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a node that is closed or has a PR is kept whatever its anchors" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    accessor, issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), ui: ui)
    gone = "Rests on [Rollout](https://github.com/#{REPO}/issues/1#rollout)."
    pull_request = PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/3", head: "ai/10-base")
    issues.seed("#{REPO}#10", title: "Base", parent: PLAN, pull_request: pull_request,
      body: FakePlanStore.templated_body(title: "Base", extra: gone))
    issues.seed("#{REPO}#11", title: "Dependent", parent: PLAN, blocked_by: ["#{REPO}#10"], closure: Dev::Plan::Closure::Completed,
      body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — v"], consumes: ["`thing` — #10"], extra: gone))

    When
    accessor.split("1", dry: true, err: StringIO.new)

    Then
    !(plans_dir / "split" / "gh-1").exist?
    notes(ui).include?("kept d3mlabs/demo#10 — Base")
    notes(ui).include?("kept d3mlabs/demo#11 — Dependent")
    notes(ui).last == "{{v}} staged 0 drafts in #{plans_dir / "split" / "gh-1"}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an apply refuses a rewrite of a node that changed since the stage was written" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal))
    issues.seed("#{REPO}#10", title: "Base", parent: PLAN, body: FakePlanStore.templated_body(title: "Base"))
    issues.seed("#{REPO}#11", title: "Dependent", parent: PLAN, blocked_by: ["#{REPO}#10"],
      body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — v"], consumes: ["`thing` — #10"],
        extra: "Rests on [Rollout](https://github.com/#{REPO}/issues/1#rollout)."))
    accessor.split("1", dry: true, err: StringIO.new)
    issues.edit_remotely("#{REPO}#11", body: "# Dependent\n\nEdited by hand.\n")

    When
    accessor.split("1", err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::StaleStageError
    e.message.include?("d3mlabs/demo#11 changed since the stage was written")
    issues.updates == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a manual mark the API refuses is the placement error, the node created and linked" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal))
    issues.refuse_assign!

    When
    accessor.split("1", err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::PlacementError
    e.message.include?("d3mlabs/demo#102 is created and linked, but marking it manual failed")
    issues.creates.map(&:number) == [101, 102]
    (plans_dir / "gh-102-dependent.plan.md").exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an apply whose plan fails the check afterwards says so, the nodes created" do
    Given "a stage passed the check, then a node providing nothing the root lists appeared under the plan"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    accessor, issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), ui: ui)
    accessor.split("1", dry: true, err: StringIO.new)
    issues.seed("#{REPO}#12", title: "Stray", parent: PLAN, body: FakePlanStore.templated_body(title: "Stray", provides: ["`other` — o"]))

    When
    accessor.split("1", err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::ChecksFailedError
    e.message == "d3mlabs/demo#1: 1 check failure after the split — fix the nodes by hand"
    issues.creates.map(&:number) == [101, 102]
    notes(ui).include?("failure d3mlabs/demo#12: is a sink (no sibling waits on it) whose Provides realizes no root Provides entry")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a proposal naming an amendment the plan's Amends does not carry as done is refused, nothing staged" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    amends = [{ "plan" => "plans#104", "anchor" => "scope", "change" => "name the verb" }]
    accessor, issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal(amends: amends)))

    When
    accessor.split("1", dry: true, err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::AmendsPendingError
    e.message.include?("a node never edits a plan body")
    e.message.include?("  - d3mlabs/plans#104 § scope — name the verb")
    !(plans_dir / "split").exist?
    issues.creates == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a proposal naming an amendment the plan's Amends carries as done goes through" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    amends = [{ "plan" => "plans#104", "anchor" => "scope", "change" => "name the verb" }]
    done = "\n### Amends\n\n- plans#104 § scope — the verb is named (done 2026-12-19)\n"
    accessor, _issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal(amends: amends)), body: root_body(amends: done))

    When
    accessor.split("1", dry: true, err: StringIO.new)

    Then
    (plans_dir / "split" / "gh-1").children.size == 2

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a proposed node that reads as editing a plan body is refused" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    second = { "title" => "Amend plans#104", "in" => "Rewrite plans#104's Scope." }
    accessor, _issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal(second: second)))

    When
    accessor.split("1", dry: true, err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::PlanEditNodeError
    e.message.include?("01-amend-plans-104.plan.md reads as editing a plan body")
    !(plans_dir / "split").exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a manual node under a plan with no champion is refused" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, _issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), body: root_body(champion: "Champion:"))

    When
    accessor.split("1", dry: true, err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::NoChampionError
    e.message.include?("01-dependent.plan.md is manual and d3mlabs/demo#1 names no `Champion:`")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an output the parser refuses gets one repair round, then the typed refusal" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    agent = SplitScriptedAgent.new("I cannot.", "{\"nodes\": []}")
    accessor, _issues, _plans_dir = build_env(dir, agent, ui: ui)

    When
    accessor.split("1", dry: true, err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::ProposalRefusedError
    e.message.include?("twice: the proposal lists no nodes")
    agent.calls.size == 2
    agent.calls.fetch(1)[:prompt].include?("PREVIOUS PROPOSAL REFUSED — fix this and answer again:\nthe output carries no JSON object")
    notes(ui).include?("the proposal was refused: the output carries no JSON object")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a pass that stops before answering is the typed refusal" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, _issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal, stop: "cancelled"))

    When
    accessor.split("1", dry: true, err: StringIO.new)

    Then
    raises Dev::Plan::Accessor::ProposalRefusedError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a proposal the check fails is refused with the findings, the draft named, nothing staged" do
    Given "Dependent provides nothing the root lists"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    second = { "provides" => [{ "name" => "other", "text" => "o" }] }
    accessor, _issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal(second: second)), ui: ui)

    When
    accessor.split("1", dry: true, err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::ChecksFailedError
    e.message == "d3mlabs/demo#1: the proposal fails 2 checks — nothing staged"
    notes(ui).include?("failure d3mlabs/demo#1: Provides `verb` is realized by no child")
    notes(ui).include?("failure 01-dependent.plan.md: is a sink (no sibling waits on it) whose Provides realizes no root Provides entry")
    !(plans_dir / "split").exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a plan with no Problem / Opportunity cannot be split" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, _issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), body: "# Plan\n\nA line.\n")

    When
    accessor.split("1", dry: true, err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::UsageError
    e.message.include?("has no `## Problem / Opportunity` to split from")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a malformed ref is a usage error" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, _issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal))

    When
    accessor.split("nope", err: StringIO.new)

    Then
    raises Dev::Plan::Accessor::UsageError

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
