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
# the slice the split does not write answers from the whole-port fake,
# and the creations and label writes join its `writes` record in order.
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
    @writes << [:create, ref.to_s, title]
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

  def labels(ref)
    @facts.fetch(ref)[:labels].dup
  end

  def add_labels(ref, names)
    @writes << [:add_labels, ref.to_s, names]
    @facts.fetch(ref)[:labels] |= names
    mirror(ref)
    @facts.fetch(ref)[:labels].dup
  end

  # Make assignment fail, as gh does for a login that is not a collaborator.
  def refuse_assign!
    @refuse_assign = true
  end

  def assign(ref, login)
    raise Dev::Plan::Issues::Error, "gh api repos/#{ref.owner_repo}/issues/#{ref.number}/assignees failed: HTTP 422" if @refuse_assign

    @facts.fetch(ref)[:assignees] |= [login]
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
    @calls << { prompt: prompt, cwd: cwd, model: model, force: force, verb: verb, out: out, resume: resume }
    text = @texts.size > 1 ? @texts.shift : @texts.fetch(0)
    Dev::Agent::RunResult.new(session_id: "s-#{@calls.size}", stop_reason: @stop, text: text, model: "acme-large-v2", resumes: [], usage: nil)
  end
end unless defined?(SplitScriptedAgent)

# A settings stand-in: the org plans repo fixed, and the machine's
# `plan.split_hold` — the unset default by default.
class SplitFakeSettings
  # @param split_hold [Boolean] whether `--apply` holds an unheld plan
  def initialize(split_hold: true)
    @split_hold = split_hold
  end

  attr_reader :split_hold
  alias plan_split_hold split_hold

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
# the stage in the plan's `## Subtasks` with a draft per node, the
# apply, the re-run's reconciliation by slug, and each refusal.
transform!(RSpock::AST::Transformation)
class Dev::Plan::AccessorSplitTest < Minitest::Test
  REPO = "d3mlabs/demo"
  PLAN = "#{REPO}#1".freeze
  STAGED_MARKER = "<!-- dev-plan:subtasks staged -->"
  APPLIED_MARKER = "<!-- dev-plan:subtasks applied -->"

  def root_body(champion: "Champion: @jp", amends: "", target_repos: nil)
    <<~MARKDOWN
      # Plan
      #{target_repos && "\nTarget repos: #{target_repos}\n"}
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
  def two_node_proposal(amends: nil, second: {}, target_repos: nil)
    data = { "nodes" => [
      { "title" => "Base", "goal" => "Why.", "success_criteria" => ["works"], "in" => "Base.", "out" => "Rest.", "near" => [1],
        "provides" => [{ "name" => "thing", "text" => "the thing" }] },
      { "title" => "Dependent", "manual" => true, "goal" => "Why.", "success_criteria" => ["run `dev x`"], "in" => "Dep.",
        "out" => "Rest.", "provides" => [{ "name" => "verb", "text" => "the verb" }],
        "consumes" => [{ "name" => "thing", "from" => 0 }] }.merge(second),
    ] }
    data["amends"] = amends if amends
    data["target_repos"] = target_repos if target_repos
    JSON.generate(data)
  end

  # @param labels [Array<String>] the plan's labels as seeded — `held` for a plan as `new` leaves it
  # @param settings [SplitFakeSettings] the machine's settings
  def build_env(dir, agent, ui: RecordingUi.new, body: root_body, labels: [], settings: SplitFakeSettings.new)
    project = File.join(dir, "repo")
    FileUtils.mkdir_p(project)
    system("git", "init", "-q", project, exception: true)
    system("git", "-C", project, "remote", "add", "origin", "git@github.com:#{REPO}.git", exception: true)
    store = FakePlanStore.new
    issues = MirroringPlanIssues.new(store).seed(PLAN, title: "Plan", body: body, labels: labels)
    accessor = Dev::Plan::Accessor.new(
      project_root: Pathname.new(project), ui: ui, issues: issues, settings: settings,
      merge_base: Dev::Plan::MergeBase.new(state_dir: File.join(dir, "state")), host_service: SplitNoopHostService.new,
      store: store, agent: agent, build_records: Dev::Plan::BuildRecords.new(root: Pathname.new(dir) / "plan-builds"),
    )
    [accessor, issues, Pathname.new(project) / ".cursor" / "plans"]
  end

  def notes(ui)
    ui.events.select { |event| event.kind == :note }.map(&:text)
  end

  def plan_ref
    Dev::Plan::IssueRef.parse(PLAN, default_repo: REPO)
  end

  # The plan's `## Subtasks` section as GitHub holds it, heading included.
  def subtasks_of(issues)
    body = Dev::Plan::Body.parse(issues.body_of(PLAN), owner_repo: REPO)
    (["## Subtasks"] + body.subtasks_lines).join("\n").strip
  end

  def draft(plans_dir, slug)
    plans_dir / "split-gh-1-#{slug}.plan.md"
  end

  test "a bare split proposes with the agent, stages the proposal in the plan's `## Subtasks` and renders a draft per node, creating nothing" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    agent = SplitScriptedAgent.new(two_node_proposal)
    accessor, issues, plans_dir = build_env(dir, agent, ui: ui)
    err = StringIO.new

    When
    accessor.split("1", model: "acme-mini", err: err)

    Then "the agent ran once on the plan's body, under the split verb, in the checkout, streaming to err"
    agent.calls.size == 1
    agent.calls.fetch(0)[:prompt].include?("PLAN d3mlabs/demo#1: Plan")
    agent.calls.fetch(0)[:prompt].include?("Nothing splits.")
    [agent.calls.fetch(0)[:verb], agent.calls.fetch(0)[:model], agent.calls.fetch(0)[:force]] == ["split", "acme-mini", true]
    agent.calls.fetch(0)[:cwd] == (plans_dir.parent.parent).to_s
    agent.calls.fetch(0)[:out].equal?(err)

    # the section is on GitHub, one line per node, every fact of the node on its line
    subtasks_of(issues) == "## Subtasks\n#{STAGED_MARKER}\n- base: Base — repo d3mlabs/demo\n- dependent: Dependent — repo d3mlabs/demo — manual — consumes base"
    (plans_dir / "gh-1-plan.plan.md").read.include?(STAGED_MARKER)

    # each draft is an unlinked plan file beside the pulled plan, its header the slug and plan, its body the node's
    plans_dir.children.map { |path| path.basename.to_s }.sort == ["gh-1-plan.plan.md", "split-gh-1-base.plan.md", "split-gh-1-dependent.plan.md"]
    base = draft(plans_dir, "base").read
    base.start_with?("<!-- ai-flow\nslug: base\nplan: d3mlabs/demo#1\n-->\n# Base\n")
    base.include?("#### Out\n\nRest.\n- d3mlabs/demo#dependent — Dependent\n")
    dependent = draft(plans_dir, "dependent").read
    dependent.start_with?("<!-- ai-flow\nslug: dependent\nplan: d3mlabs/demo#1\n-->\n# Dependent\n")
    !dependent.include?("Manual:")
    !dependent.include?("Repo:")
    dependent.include?("- `thing` — d3mlabs/demo#base\n")
    Dev::Plan::Content.parse(dependent).header.nil?
    Dev::Plan::Body.parse(Dev::Plan::Content.parse(dependent).body, owner_repo: REPO).templated?
    issues.creates == []
    issues.reorders == []
    notes(ui).include?("create — Base: #{draft(plans_dir, "base")}")
    notes(ui).include?("create — Dependent (manual): #{draft(plans_dir, "dependent")}")
    notes(ui).last == "{{v}} staged 2 nodes in d3mlabs/demo#1's `## Subtasks` — edit the drafts, then `dev plan split d3mlabs/demo#1 --apply`"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a split re-run over staged drafts rewrites the section from the files, asking no proposal" do
    Given "a staged split, the Dependent draft retitled and its Consumes dropped by hand"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    agent = SplitScriptedAgent.new(two_node_proposal)
    accessor, issues, plans_dir = build_env(dir, agent, ui: ui)
    accessor.split("1", err: StringIO.new)
    file = draft(plans_dir, "dependent")
    file.write(file.read.sub("# Dependent\n", "# The dependent\n").sub("- `thing` — d3mlabs/demo#base\n", "Nothing\n"))

    When
    accessor.split("1", err: StringIO.new)

    Then
    agent.calls.size == 1
    subtasks_of(issues) == "## Subtasks\n#{STAGED_MARKER}\n- base: Base — repo d3mlabs/demo\n- dependent: The dependent — repo d3mlabs/demo — manual"
    notes(ui).include?("re-reading the drafts of d3mlabs/demo#1's `## Subtasks` — no proposal asked")
    notes(ui).include?("create — The dependent (manual): #{file}")
    issues.creates == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a split re-run with one draft gone proposes again, and the draft that remains is the spec for its slug — not re-rendered" do
    Given "a staged split, the Base draft edited by hand and the Dependent draft deleted"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    agent = SplitScriptedAgent.new(two_node_proposal)
    accessor, issues, plans_dir = build_env(dir, agent, ui: ui)
    accessor.split("1", err: StringIO.new)
    base = draft(plans_dir, "base")
    base.write(base.read.sub("# Base\n", "# The base, by hand\n"))
    draft(plans_dir, "dependent").delete

    When
    accessor.split("1", err: StringIO.new)

    Then
    agent.calls.size == 2
    base.read.include?("# The base, by hand\n")
    draft(plans_dir, "dependent").exist?
    subtasks_of(issues) == "## Subtasks\n#{STAGED_MARKER}\n- base: The base, by hand — repo d3mlabs/demo\n- dependent: Dependent — repo d3mlabs/demo — manual — consumes base"
    issues.creates == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "--apply creates the staged nodes blockers first through link's path, placed, marked, ordered, checked, and rewrites the section as the map" do
    Given "a staged split"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    agent = SplitScriptedAgent.new(two_node_proposal)
    accessor, issues, plans_dir = build_env(dir, agent, ui: ui)
    accessor.split("1", err: StringIO.new)
    store = issues.store

    When
    accessor.split("1", apply: true, err: StringIO.new)

    Then "no second agent pass; Base then Dependent; each draft is gone, linked to its issue at the conventional path"
    agent.calls.size == 1
    issues.creates.map(&:number) == [101, 102]
    plans_dir.children.map { |path| path.basename.to_s }.sort == ["gh-1-plan.plan.md", "gh-101-base.plan.md", "gh-102-dependent.plan.md"]
    (plans_dir / "gh-101-base.plan.md").read.start_with?("<!-- ai-flow\nissue: d3mlabs/demo#101\n")

    # the section is the map, nothing in the children carries identity
    subtasks_of(issues) == "## Subtasks\n#{APPLIED_MARKER}\n- base: d3mlabs/demo#101 — Base\n- dependent: d3mlabs/demo#102 — Dependent"
    base, dependent = store.fetch(plan_ref).nodes
    [base.title, dependent.title] == ["Base", "Dependent"]
    [base.parent.to_s, dependent.parent.to_s] == [PLAN, PLAN]
    dependent.blocked_by == [base.ref]
    dependent.body.consumes.map(&:refs) == [[base.ref]]
    [dependent.labels, dependent.assignees] == [["manual"], ["jp"]]
    [base.labels, base.assignees] == [[], []]
    !dependent.body.text.include?("slug:")
    base.body.text.include?("- demo#102 — Dependent\n")
    !base.body.text.include?("#dependent")
    (plans_dir / "gh-101-base.plan.md").read.include?("- demo#102 — Dependent\n")
    issues.reorders == [[base.parent, [base.ref, dependent.ref]]]
    notes(ui).include?("{{v}} created d3mlabs/demo#102 — Dependent (https://github.com/d3mlabs/demo/issues/102) — sub-issue of d3mlabs/demo#1 — blocked by d3mlabs/demo#101 — manual, assigned to @jp")
    notes(ui).include?("{{v}} d3mlabs/demo#1 lists 2 nodes: d3mlabs/demo#101, d3mlabs/demo#102")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "--apply on a plan whose root lacks `held` holds it before the first node is created and says so; the nodes carry no hold of their own" do
    Given "a staged split of an unheld plan — one built at least once, its hold long lifted"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    accessor, issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), ui: ui)
    accessor.split("1", err: StringIO.new)
    issues.writes.clear

    When
    accessor.split("1", apply: true, err: StringIO.new)

    Then "the label write on the plan precedes the first creation in the recorded writes"
    issues.writes.index([:add_labels, PLAN, ["held"]]) < issues.writes.index { |write| write.first == :create }
    issues.labels(plan_ref) == ["held"]
    notes(ui).include?("held d3mlabs/demo#1 — its new nodes wait for review; build d3mlabs/demo#1 lifts it")
    base, dependent = issues.store.fetch(plan_ref).nodes
    [base.labels, dependent.labels] == [[], ["manual"]]
    issues.writes.none? { |write| write.first == :add_labels && write.fetch(2).include?("held") && write.fetch(1) != PLAN }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "--apply on a held plan leaves the hold as it stands and says nothing of it" do
    Given "a staged split of a plan held as `new` left it"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    accessor, issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), ui: ui, labels: ["held"])
    accessor.split("1", err: StringIO.new)
    issues.writes.clear

    When
    accessor.split("1", apply: true, err: StringIO.new)

    Then
    issues.writes.none? { |write| write.first == :add_labels && write.fetch(1) == PLAN }
    issues.labels(plan_ref) == ["held"]
    notes(ui).none? { |note| note.start_with?("held ") }
    issues.creates.map(&:number) == [101, 102]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "plan.split_hold false leaves an unheld plan as it stands: the nodes are created in front of whatever drives it" do
    Given "a staged split of an unheld plan, on a machine whose deployment reviews nowhere"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    accessor, issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), ui: ui, settings: SplitFakeSettings.new(split_hold: false))
    accessor.split("1", err: StringIO.new)

    When
    accessor.split("1", apply: true, err: StringIO.new)

    Then
    issues.labels(plan_ref) == []
    issues.writes.none? { |write| write.first == :add_labels && write.fetch(1) == PLAN }
    notes(ui).none? { |note| note.start_with?("held ") }
    issues.creates.map(&:number) == [101, 102]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a plan.split_hold the settings refuse stops the apply before anything is pulled or written" do
    Given "a staged split on a machine whose plan.split_hold is refused at load — the bare verb never reads it"
    dir = Dir.mktmpdir("split-acc-")
    settings = SplitFakeSettings.new
    settings.define_singleton_method(:plan_split_hold) { raise Dev::Settings::InvalidSettingError, "plan.split_hold is `maybe` (from user); it must be `true` or `false`." }
    accessor, issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), settings: settings)
    accessor.split("1", err: StringIO.new)
    issues.writes.clear

    When
    accessor.split("1", apply: true, err: StringIO.new)

    Then
    e = raises Dev::Settings::InvalidSettingError
    e.message == "plan.split_hold is `maybe` (from user); it must be `true` or `false`."
    issues.writes == []
    issues.creates == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the applied plan passes graph --check" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, _issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal))

    When "staging, applying, then checking"
    accessor.split("1", err: StringIO.new)
    accessor.split("1", apply: true, err: StringIO.new)
    accessor.graph("1", check: true)

    Then
    true

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "--apply refuses #{label}" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, _issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal))
    accessor.split("1", err: StringIO.new) if staged
    (plans_dir / "split-gh-1-dependent.plan.md").delete if staged

    When
    accessor.split("1", apply: true, err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::UsageError
    e.message == message

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                                         | staged | message
    "a plan with nothing staged"                  | false  | "d3mlabs/demo#1 has no staged `## Subtasks` — `dev plan split d3mlabs/demo#1` stages one"
    "a staged entry whose draft file is deleted"  | true   | "d3mlabs/demo#1's `## Subtasks` stages dependent with no draft file — `dev plan split d3mlabs/demo#1` renders it"
  end

  test "a re-run reconciles by slug: keeps a node whose anchors the plan still has, rewrites one resting on an anchor the plan lost, and reports a stale one" do
    Given "Base intact, Dependent on a gone anchor, Old not in the proposal — nodes made before the map, adopted under their titles' slugs"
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
    accessor.split("1", err: StringIO.new)
    staged = subtasks_of(issues)
    drafts = plans_dir.children.map { |path| path.basename.to_s }.grep(/\Asplit-/).sort
    draft = draft(plans_dir, "dependent").read
    accessor.split("1", apply: true, err: StringIO.new)

    Then "the section: Base and Old as they stand, Dependent to rewrite with its instant; one draft, its Consumes naming #10"
    staged == "## Subtasks\n#{STAGED_MARKER}\n- base: d3mlabs/demo#10 — Base\n- old: d3mlabs/demo#12 — Old\n" \
      "- dependent: Dependent — repo d3mlabs/demo — manual — consumes demo#10 — rewrites d3mlabs/demo#11 @ 2026-12-19T10:00:00Z"
    drafts == ["split-gh-1-dependent.plan.md"]
    draft.include?("- `thing` — demo#10\n")
    notes(ui).include?("kept d3mlabs/demo#10 — Base")
    notes(ui).include?("rewrite d3mlabs/demo#11 — Dependent (manual): #{draft(plans_dir, "dependent")}")
    notes(ui).include?("d3mlabs/demo#12 — Old is not in the proposal; close it by hand if it is stale")

    # the apply rewrites #11 in place, the map holds all three under their slugs
    issues.creates == []
    issues.updates.map(&:number).include?(11)
    issues.body_of("#{REPO}#11").include?("- `verb` — the verb\n")
    (plans_dir / "gh-11-dependent.plan.md").read.include?("- `verb` — the verb\n")
    !draft(plans_dir, "dependent").exist?
    subtasks_of(issues) == "## Subtasks\n#{APPLIED_MARKER}\n- base: d3mlabs/demo#10 — Base\n- old: d3mlabs/demo#12 — Old\n- dependent: d3mlabs/demo#11 — Dependent"
    issues.reorders.size == 1
    issues.reorders.fetch(0).fetch(1).map(&:number) == [10, 12, 11]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a re-run over an applied plan reconciles against the map: a retitled node keeps its issue, a new slug is a new node" do
    Given "an applied split, then a proposal retitling Dependent under its slug and adding a third node"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    second = { "title" => "The dependent, renamed", "slug" => "dependent" }
    third = { "title" => "Third", "slug" => "third", "goal" => "Why.", "success_criteria" => ["done"], "in" => "Third.", "out" => "Rest.",
              "provides" => [{ "name" => "verb", "text" => "the verb too" }] }
    data = JSON.parse(two_node_proposal(second: second))
    data["nodes"] << third
    agent = SplitScriptedAgent.new(two_node_proposal, JSON.generate(data))
    accessor, issues, plans_dir = build_env(dir, agent, ui: ui)
    accessor.split("1", err: StringIO.new)
    accessor.split("1", apply: true, err: StringIO.new)
    # The applied nodes rest on no anchor the plan lost, so the re-run keeps them; Dependent's rename is a title on the same slug.
    issues.edit_remotely("#{REPO}#102", body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — the verb"], consumes: ["`thing` — #101"],
      extra: "Rests on [Rollout](https://github.com/#{REPO}/issues/1#rollout)."))

    When
    accessor.split("1", err: StringIO.new)
    staged = subtasks_of(issues)
    accessor.split("1", apply: true, err: StringIO.new)

    Then "the prompt named each node's slug; Dependent is rewritten under its slug with the new title, Third is created"
    agent.calls.fetch(1)[:prompt].include?("NODE d3mlabs/demo#102: Dependent (open) — slug dependent")
    staged.include?("- base: d3mlabs/demo#101 — Base\n")
    staged.include?("- dependent: The dependent, renamed — repo d3mlabs/demo — manual — consumes demo#101 — rewrites d3mlabs/demo#102 @ ")
    staged.include?("- third: Third — repo d3mlabs/demo")
    issues.creates.map(&:number) == [101, 102, 103]
    issues.store.fetch(plan_ref).nodes.map { |node| [node.ref.number, node.title] }.sort == [[101, "Base"], [102, "The dependent, renamed"], [103, "Third"]]
    subtasks_of(issues) == "## Subtasks\n#{APPLIED_MARKER}\n- base: d3mlabs/demo#101 — Base\n- dependent: d3mlabs/demo#102 — The dependent, renamed\n- third: d3mlabs/demo#103 — Third"
    (plans_dir / "gh-103-third.plan.md").exist?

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
    accessor.split("1", err: StringIO.new)
    accessor.split("1", apply: true, err: StringIO.new)

    Then "the rewrite is blocked by Base as well, the unrelated edge kept, the check clean, the note naming the edge"
    dependent = issues.store.fetch(plan_ref).nodes.find { |node| node.title == "Dependent" }
    T.must(dependent).blocked_by.map(&:to_s).sort == ["#{REPO}#10", "#{REPO}#7"]
    notes(ui).include?("{{v}} rewrote d3mlabs/demo#11 — Dependent — blocked by d3mlabs/demo#10")
    issues.updates.map(&:number).include?(11)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a kept node whose proposal names a Consumes entry it lacks is staged as its own body plus the entry, and the apply adds the edge with the prose untouched" do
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
    accessor.split("1", err: StringIO.new)
    staged = subtasks_of(issues)
    draft = draft(plans_dir, "dependent").read
    accessor.split("1", apply: true, err: StringIO.new)

    Then "one draft: Dependent's own body under the draft header, the entry in the empty section; " \
      "the apply: the edge to Base added, the unrelated one kept, the prose and marks as they were"
    staged.include?("- dependent: Dependent — repo d3mlabs/demo — manual — consumes demo#10 — rewrites d3mlabs/demo#11 @ 2026-12-19T10:00:00Z")
    draft.start_with?("<!-- ai-flow\nslug: dependent\nplan: d3mlabs/demo#1\n-->\n# Dependent\n\n## Problem / Opportunity\n")
    draft.include?("- `verb` — the author's words\n")
    draft.include?("#### Consumes\n\n- `thing` — demo#10\n\nThe author's design paragraph.\n")
    notes(ui).include?("kept d3mlabs/demo#10 — Base")
    notes(ui).include?("kept d3mlabs/demo#11 — Dependent — Consumes gains `thing`: #{draft(plans_dir, "dependent")}")
    dependent = issues.store.fetch(plan_ref).nodes.find { |node| node.title == "Dependent" }
    T.must(dependent).blocked_by.map(&:to_s).sort == ["#{REPO}#10", "#{REPO}#7"]
    [T.must(dependent).labels, T.must(dependent).assignees] == [["manual"], ["al"]]
    issues.creates == []
    issues.updates.map(&:number).include?(11)
    body = issues.body_of("#{REPO}#11")
    body.include?("- `verb` — the author's words\n")
    body.include?("#### Consumes\n\n- `thing` — demo#10\n\nThe author's design paragraph.\n")
    !body.include?("slug:")
    (plans_dir / "gh-11-dependent.plan.md").read.include?("- `thing` — demo#10\n")
    notes(ui).include?("{{v}} rewrote d3mlabs/demo#11 — Dependent — blocked by d3mlabs/demo#10")
    !draft(plans_dir, "dependent").exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a kept node whose Consumes already carry the proposal's entries stages nothing to create: the section is the map, no draft" do
    Given "Dependent already consuming `thing` from Base, with the edge"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    accessor, issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), ui: ui)
    issues.seed("#{REPO}#10", title: "Base", parent: PLAN, body: FakePlanStore.templated_body(title: "Base"))
    issues.seed("#{REPO}#11", title: "Dependent", parent: PLAN, blocked_by: ["#{REPO}#10"],
      body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — v"], consumes: ["`thing` — #10"]))

    When
    accessor.split("1", err: StringIO.new)

    Then
    plans_dir.children.map { |path| path.basename.to_s } == ["gh-1-plan.plan.md"]
    subtasks_of(issues) == "## Subtasks\n#{STAGED_MARKER}\n- base: d3mlabs/demo#10 — Base\n- dependent: d3mlabs/demo#11 — Dependent"
    notes(ui).include?("kept d3mlabs/demo#11 — Dependent")
    notes(ui).last == "{{v}} staged 0 nodes in d3mlabs/demo#1's `## Subtasks` — edit the drafts, then `dev plan split d3mlabs/demo#1 --apply`"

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
    accessor.split("1", err: StringIO.new)

    Then
    plans_dir.children.map { |path| path.basename.to_s } == ["gh-1-plan.plan.md"]
    notes(ui).include?("kept d3mlabs/demo#11 — Dependent — the proposal adds Consumes `thing`, not applied: it has a PR")
    issues.updates.map(&:number) == [1]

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
    accessor.split("1", err: StringIO.new)

    Then
    plans_dir.children.map { |path| path.basename.to_s } == ["gh-1-plan.plan.md"]
    notes(ui).include?("kept d3mlabs/demo#10 — Base")
    notes(ui).include?("kept d3mlabs/demo#11 — Dependent")
    notes(ui).last == "{{v}} staged 0 nodes in d3mlabs/demo#1's `## Subtasks` — edit the drafts, then `dev plan split d3mlabs/demo#1 --apply`"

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
    accessor.split("1", err: StringIO.new)
    issues.edit_remotely("#{REPO}#11", body: "# Dependent\n\nEdited by hand.\n")

    When
    accessor.split("1", apply: true, err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::StaleStageError
    e.message == "d3mlabs/demo#11 changed since the stage was written (2026-12-19T09:00:00Z) — run `dev plan split d3mlabs/demo#1` again"
    !issues.updates.map(&:number).include?(11)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a manual mark the API refuses is the placement error, the node created and linked" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal))
    accessor.split("1", err: StringIO.new)
    issues.refuse_assign!

    When
    accessor.split("1", apply: true, err: StringIO.new)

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
    accessor.split("1", err: StringIO.new)
    issues.seed("#{REPO}#12", title: "Stray", parent: PLAN, body: FakePlanStore.templated_body(title: "Stray", provides: ["`other` — o"]))

    When
    accessor.split("1", apply: true, err: StringIO.new)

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
    accessor.split("1", err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::AmendsPendingError
    e.message.include?("a node never edits a plan body")
    e.message.include?("  - d3mlabs/plans#104 § scope — name the verb")
    plans_dir.children.map { |path| path.basename.to_s } == ["gh-1-plan.plan.md"]
    !issues.body_of(PLAN).include?("## Subtasks")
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
    accessor.split("1", err: StringIO.new)

    Then
    plans_dir.children.map { |path| path.basename.to_s }.grep(/\Asplit-/).size == 2

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a proposal whose target_repos reach beyond the plan's `Target repos:` grows the line, says so, and routes a node there" do
    Given "a plan routing to its own repo; the proposal computed a second adopter and put the manual node in it"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    proposal = two_node_proposal(second: { "repo" => "d3mlabs/other" }, target_repos: ["d3mlabs/demo", "d3mlabs/other"])
    accessor, issues, plans_dir = build_env(dir, SplitScriptedAgent.new(proposal), ui: ui, body: root_body(target_repos: "d3mlabs/demo"))

    When
    accessor.split("1", err: StringIO.new)

    Then "the line on GitHub and in the file names both; the node's repo is within it; the note names what was added"
    Dev::Plan::Body.parse(issues.body_of(PLAN), owner_repo: REPO).target_repos == ["d3mlabs/demo", "d3mlabs/other"]
    (plans_dir / "gh-1-plan.plan.md").read.include?("\nTarget repos: d3mlabs/demo, d3mlabs/other\n")
    subtasks_of(issues).include?("- dependent: Dependent — repo d3mlabs/other — manual — consumes base")
    notes(ui).include?("`Target repos:` gains d3mlabs/other — the split's nodes reach it")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a proposal whose target_repos are within the plan's `Target repos:` leaves the line as it stands and says nothing of it" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    proposal = two_node_proposal(target_repos: ["d3mlabs/demo"])
    accessor, issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(proposal), ui: ui, body: root_body(target_repos: "d3mlabs/demo <!-- scope -->"))

    When
    accessor.split("1", err: StringIO.new)

    Then
    issues.body_of(PLAN).include?("\nTarget repos: d3mlabs/demo <!-- scope -->\n")
    notes(ui).none? { |note| note.include?("Target repos") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an overlong title is not a refusal: the agent runs once, the draft carries the cut title, and the note says so" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    agent = SplitScriptedAgent.new(two_node_proposal(second: { "title" => "Dependent: #{"x" * 250}" }))
    accessor, _issues, plans_dir = build_env(dir, agent, ui: ui)

    When
    accessor.split("1", err: StringIO.new)

    Then
    agent.calls.size == 1
    draft(plans_dir, "dependent").read.include?("# Dependent\n")
    notes(ui).any? { |note| note.start_with?("node 1's title was 261 characters — cut to 9 at a clause") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a proposed node that reads as editing a plan body is refused" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    second = { "title" => "Amend plans#104", "in" => "Rewrite plans#104's Scope." }
    accessor, issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal(second: second)))

    When
    accessor.split("1", err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::PlanEditNodeError
    e.message == "amend-plans-104 (#{draft(plans_dir, "amend-plans-104")}) reads as editing a plan body — a spec edit is an `### Amends` entry, not a node"
    plans_dir.children.map { |path| path.basename.to_s } == ["gh-1-plan.plan.md"]
    !issues.body_of(PLAN).include?("## Subtasks")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a manual node under a plan with no champion is refused" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, _issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), body: root_body(champion: "Champion:"))

    When
    accessor.split("1", err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::NoChampionError
    e.message == "dependent is manual and d3mlabs/demo#1 names no `Champion:` to assign it to"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "no proposal at all is asked again from scratch, once; a second nothing is the typed refusal" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    agent = SplitScriptedAgent.new("I cannot.", "{\"nodes\": []}")
    accessor, _issues, _plans_dir = build_env(dir, agent, ui: ui)

    When
    accessor.split("1", err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::ProposalRefusedError
    e.message.include?("twice: the proposal lists no nodes")
    agent.calls.size == 2
    agent.calls.fetch(1)[:resume].nil?
    agent.calls.fetch(1)[:prompt].include?("PREVIOUS PROPOSAL REFUSED — fix this and answer again:\nthe output carries no JSON object")
    notes(ui).include?("the proposal was refused: the output carries no JSON object")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a proposal needing repairs is repaired in the same session: the findings and the proposal go back, the repaired answer is read" do
    Given "a first answer whose second node lacks its In and names a sibling by index in its Out; a second answer that fixes both"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    broken = two_node_proposal(second: { "in" => "", "out" => "Beside node 0." })
    agent = SplitScriptedAgent.new("Here:\n#{broken}\nDone.", two_node_proposal)
    accessor, issues, _plans_dir = build_env(dir, agent, ui: ui)

    When
    accessor.split("1", err: StringIO.new)

    Then "the second call resumed the first's session with a repair prompt carrying the findings and the JSON, not the plan"
    agent.calls.size == 2
    agent.calls.fetch(1)[:resume] == "s-1"
    repair = agent.calls.fetch(1)[:prompt]
    repair.start_with?("REPAIR — your proposal was read")
    repair.include?("- node 1 (\"Dependent\") lacks a non-empty \"in\"")
    repair.include?("- node 1 (\"Dependent\")'s \"out\" names a sibling by its index (\"node 0\")")
    repair.include?(broken)
    !repair.include?("PLAN d3mlabs/demo#1")
    notes(ui).include?("the proposal needs 2 repairs — asking the agent, same session:")
    subtasks_of(issues).include?("- dependent: Dependent — repo d3mlabs/demo — manual — consumes base")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a repair that comes back still needing one is the typed refusal" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    broken = two_node_proposal(second: { "in" => "" })
    accessor, _issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(broken, broken))

    When
    accessor.split("1", err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::ProposalRefusedError
    e.message.include?("twice: node 1 (\"Dependent\") lacks a non-empty \"in\"")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a pass that stops before answering is the typed refusal" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, _issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal, stop: "cancelled"))

    When
    accessor.split("1", err: StringIO.new)

    Then
    raises Dev::Plan::Accessor::ProposalRefusedError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a proposal the check fails is refused with the findings naming the slug, nothing staged" do
    Given "Dependent provides nothing the root lists"
    dir = Dir.mktmpdir("split-acc-")
    ui = RecordingUi.new
    second = { "provides" => [{ "name" => "other", "text" => "o" }] }
    accessor, issues, plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal(second: second)), ui: ui)

    When
    accessor.split("1", err: StringIO.new)

    Then
    e = raises Dev::Plan::Accessor::ChecksFailedError
    e.message == "d3mlabs/demo#1: the proposal fails 2 checks — nothing staged"
    notes(ui).include?("failure d3mlabs/demo#1: Provides `verb` is realized by no child")
    notes(ui).include?("failure dependent: is a sink (no sibling waits on it) whose Provides realizes no root Provides entry")
    plans_dir.children.map { |path| path.basename.to_s } == ["gh-1-plan.plan.md"]
    !issues.body_of(PLAN).include?("## Subtasks")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a plan with no Problem / Opportunity cannot be split" do
    Given
    dir = Dir.mktmpdir("split-acc-")
    accessor, _issues, _plans_dir = build_env(dir, SplitScriptedAgent.new(two_node_proposal), body: "# Plan\n\nA line.\n")

    When
    accessor.split("1", err: StringIO.new)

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
