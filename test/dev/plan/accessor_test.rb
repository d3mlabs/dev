# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "tmpdir"
require "fileutils"
require "json"
require "pathname"
require "stringio"
require "support/fake_plan_actions"
require "support/fake_plan_store"
require "support/plan_pull_requests"
require "support/fake_plan_runs"
require "support/recording_ui"
require "support/standing_workspace"
require "support/fake_plan_executor"
require "support/fake_screen"
require "support/answering_ui"
require "support/child_lock_holder"
require "support/fake_plan_issues"

# A settings stand-in with a fixed org plans repo (no config file needed).
class FakePlanSettings
  # @param pools [Boolean] whether the deployment named the plan pools;
  #   without them a dispatched build has nowhere to go
  # @param plan_jobs [Integer, nil] the machine's `plan.jobs` cap; none by default
  # @param plan_watch_tick [Integer] the machine's `plan.watch_tick`, in
  #   seconds; the unset default by default
  # @param plan_driver [String, nil] the machine's `plan.driver`, the login a driver drives as; unset by default, so the token's stands in
  # @param unused_aliases [Array<Dev::Settings::UnusedAlias>] the retired keys set on this machine, as the real settings report them
  def initialize(pools: true, plan_jobs: nil, plan_watch_tick: Dev::Settings::DEFAULT_PLAN_WATCH_TICK, plan_driver: nil, unused_aliases: [])
    @pools = pools
    @plan_jobs = plan_jobs
    @plan_watch_tick = plan_watch_tick
    @plan_driver = plan_driver
    @unused_aliases = unused_aliases
  end

  attr_reader :plan_jobs, :plan_watch_tick, :plan_driver, :unused_aliases

  def plans_repo
    "d3mlabs/plans"
  end

  def default_org
    "d3mlabs"
  end

  def plan_runner
    pool(Dev::Settings::PLAN_RUNNER_KEY, "ai-build")
  end

  private

  def pool(key, label)
    raise Dev::Settings::MissingSettingError, "no runner label configured for `#{key}`" unless @pools

    label
  end
end unless defined?(FakePlanSettings)

# A host service stand-in: plan flows are under test here, and the real
# service would read the machine's config and touch user-global dirs.
# A real HostService subclass so the accessor's typed seam accepts it; the
# hook-point verbs the plan command calls are no-ops (host hygiene is not
# under test here). No super in initialize: a noop needs no collaborators.
class NoopHostService < Dev::HostService
  def initialize; end
  def sync_skills(project_root: nil); end
  def sync_learnings(project_root: nil); end
end unless defined?(NoopHostService)

# A host service recording the hook-point calls, for the refresh test.
class RecordingHostService < NoopHostService
  attr_reader :calls

  def initialize
    super
    @calls = []
  end

  def sync_skills(project_root: nil)
    @calls << [:sync_skills, project_root]
  end

  def sync_learnings(project_root: nil)
    @calls << [:sync_learnings, project_root]
  end
end unless defined?(RecordingHostService)

# A node pass recording the job the accessor hands it: the accessor's one
# job for `build-node` is minting that job (refs, local vs dispatched) and
# framing the pass; the pass itself is tested with real checkouts elsewhere.
# No super in initialize: the recorder needs none of the pass's collaborators.
class RecordingNodePass < Dev::Plan::NodePass
  attr_reader :jobs

  def initialize
    @jobs = []
  end

  def call(job)
    @jobs << job
  end
end unless defined?(RecordingNodePass)

# A store that shows the mark a node's pass left, as GitHub would on the
# next read: a node whose number has a file under `marks_dir` carries an
# open PR on `ai/<n>-built` from then on. What closes the loop between a
# real `build-node` subprocess and the driver's next derivation.
class MarkedPlanStore < FakePlanStore
  def initialize(marks_dir)
    super()
    @marks_dir = marks_dir
  end

  def fetch(ref)
    @issues.each do |issue_ref, facts|
      next if facts[:pull_request] || !(@marks_dir / issue_ref.number.to_s).exist?

      facts[:pull_request] = PlanPullRequests.pull_request(
        url: "https://github.com/#{issue_ref.owner_repo}/pull/#{issue_ref.number + 100}", head: "ai/#{issue_ref.number}-built",
      )
    end
    super
  end
end unless defined?(MarkedPlanStore)

# A store over a FakePlanIssues: every issue the fake API holds reads as a
# leaf plan, so a push's drift report finds the plan it just fetched, as
# it does on GitHub where both read the same issue; the edges the fake
# API was told to add read back as the root's blocked_by. Nothing has nodes.
class IssuesPlanStore < Dev::Plan::Store
  def initialize(issues)
    super()
    @issues = issues
  end

  def fetch(ref)
    issue = @issues.get(ref.owner_repo, ref.number)
    body = Dev::Plan::Body.parse(Dev::Plan.from_issue_body(issue.body), owner_repo: ref.owner_repo)
    blocked_by = @issues.blocked_by_adds.select { |blocked, _| blocked == ref.to_s }
      .map { |_, blocker| Dev::Plan::IssueRef.parse(blocker, default_repo: ref.owner_repo) }
    Dev::Plan::Plan.new(root: Dev::Plan::Node.new(ref: ref, title: issue.title, body: body, blocked_by: blocked_by), nodes: [])
  rescue KeyError
    raise Dev::Plan::Store::UnreadableError, "#{ref} cannot be read"
  end

  def fetch_leaf(ref)
    fetch(ref).root
  end

  def open_plans(_owner_repo)
    []
  end

  def blocking(ref)
    @issues.blocked_by_adds.select { |_, blocker| blocker == ref.to_s }
      .map { |blocked, _| Dev::Plan::IssueRef.parse(blocked, default_repo: ref.owner_repo) }
  end
end unless defined?(IssuesPlanStore)

transform!(RSpock::AST::Transformation)
class Dev::Plan::AccessorTest < Minitest::Test
  include SorbetHelper

  REPO = "d3mlabs/demo"
  # The org's build user: the assignee a plan is handed to so a relay
  # driving as it starts the plan's leaves (plans#139, dev#1295).
  BUILD_USER = Dev::Plan::DriverIdentity::BUILD_USER_LOGIN
  # The token's login a driver drives as when `plan.driver` is unset —
  # what `build` over the fixture stores dispatches as.
  OPERATOR = "operator"
  # A root whose split is staged and not applied: the one check failure a
  # body alone produces (plans#137).
  STAGED_PLAN_BODY = "# Plan\n\n## Subtasks\n<!-- dev-plan:subtasks staged -->\n- a: A — repo #{REPO}\n".freeze

  # A real git repo (origin remote pointing at REPO), a fake issues API, and
  # state/skill dirs under the same tmpdir. The accessor speaks through the
  # given Ui — a fresh recording one when the test is not about what it
  # said. Returns [accessor, root, issues].
  def build_env(dir, ui: RecordingUi.new)
    project = File.join(dir, "repo")
    FileUtils.mkdir_p(project)
    FileUtils.mkdir_p(File.join(project, ".git"))
    root = Pathname.new(project)
    issues = FakePlanIssues.new
    accessor = Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: root,
      ui: ui,
      issues: issues,
      settings: FakePlanSettings.new,
      merge_base: Dev::Plan::MergeBase.new(state_dir: File.join(dir, "state")),
      host_service: NoopHostService.new,
      store: IssuesPlanStore.new(issues),
    )
    [accessor, root, issues]
  end

  def read_plan(root, name)
    plan = Dev::Plan::Content.parse((root / ".cursor" / "plans" / name).read)
    [plan.header, plan.body, plan.frontmatter]
  end

  CURSOR_FRONTMATTER = <<~YAML
    ---
    name: Local picker label
    overview: Short overview
    todos:
      - id: step-one
        content: Do the thing
        status: pending
    isProject: false
    ---
  YAML

  test "new scaffolds the tech-design template by default (bundle fallback)" do
    Given "a workspace whose repo carries no plan template"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)

    When "creating a plan"
    accessor.new_plan("Carve system", blank: false, org: false)

    Then "the issue body is the H1 plus dev's bundled template, the file is linked, the plan unheld — no label written " \
         "(plans#139, dev#1297) — and the verb is one frame: the gh create as a spin, the result and the file as notes, no staleness warning"
    issues.get(REPO, 1).body.start_with?("# Carve system\n")
    issues.get(REPO, 1).body.include?("## Problem / Opportunity")
    issues.get(REPO, 1).body.include?("## Tech design")
    header, body = read_plan(root, "gh-1-carve-system.plan.md")
    header.issue_ref == "#{REPO}#1"
    header.synced_at == issues.get(REPO, 1).updated_at
    body == issues.get(REPO, 1).body
    issues.labels(Dev::Plan::IssueRef.new(owner_repo: REPO, number: 1)) == []
    issues.writes.none? { |write| write.first == :add_labels }
    ui.rows == [
      [:frame, "Creating \"Carve system\" at #{REPO}", 0],
      [:spin, "Creating the issue at #{REPO}", 1],
      [:note, "{{v}} created #{REPO}#1 (https://github.com/#{REPO}/issues/1)", 1],
      [:note, "plan file: #{root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"}", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "new --blank creates a bare plan (no template)" do
    Given "a workspace"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)

    When "creating a blank plan"
    accessor.new_plan("Carve system", blank: true, org: false)

    Then "the issue carries only the H1 and the file is linked to it"
    issues.get(REPO, 1).body == "# Carve system\n"
    header, body = read_plan(root, "gh-1-carve-system.plan.md")
    header.issue_ref == "#{REPO}#1"
    header.synced_at == issues.get(REPO, 1).updated_at
    body == "# Carve system\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "new scaffolds dev's bundle whatever the repo commits under .github/ISSUE_TEMPLATE, and reads nothing there" do
    Given "a repo carrying a plan.md issue template of its own"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    committed = root / ".github" / "ISSUE_TEMPLATE" / "plan.md"
    FileUtils.mkdir_p(committed.dirname)
    committed.write("---\nname: Custom plan\n---\n\n## Custom section\n\nRepo flavor.\n")

    When "creating a plan"
    accessor.new_plan("Carve system", blank: false, org: false)

    Then "the body is the H1 plus the bundle, the committed file is not read, and nothing is said about templates"
    issues.get(REPO, 1).body == "# Carve system\n\n#{Dev::Plan::Templates.bundle_body}"
    ui.rows.none? { |_kind, text, _depth| text.include?("template") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "new --parent --blocked-by prefills the template: Background with the parent's anchors, Out with the parent's " \
       "other children, Consumes with one placeholder per blocker — the parent read in one spin before the create" do
    Given "a parent plan with one child already filed, and an issue in another repo to wait on"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    issues.create(REPO, title: "Theme plan", body: "# Theme plan\n")
    issues.create(REPO, title: "Sibling", body: "# Sibling\n")
    issues.seed_sub_issue(REPO, 1, ref: "#{REPO}#2", title: "Sibling")

    When "creating a templated plan under the parent, blocked by the sibling and the other repo's issue"
    accessor.new_plan("Port lane", blank: false, org: false, parent: "1", blocked_by: ["#2", "d3mlabs/dev#993"])

    Then "the three sections carry the placement, the rest of the template is the bundle's, and the local copy matches"
    body = issues.get(REPO, 3).body
    body.include?(
      "### Background\n\nPart of [#{REPO}#1](https://github.com/#{REPO}/issues/1), *Theme plan*. " \
        "Its [TL;DR](https://github.com/#{REPO}/issues/1#tldr) and [Key decisions](https://github.com/#{REPO}/issues/1#key-decisions) " \
        "are this plan's background: link the anchors it relies on, never copy them.\n\n### Scope\n",
    )
    body.include?("#### Out\n\n- #{REPO}#2 — Sibling\n\n#### Provides\n")
    body.include?("#### Consumes\n\n- `<name>` — #{REPO}#2\n- `<name>` — d3mlabs/dev#993\n\n### Amends\n")
    body.include?("#### In\n\nWhat this plan changes.\n")
    read_plan(root, "gh-3-port-lane.plan.md").fetch(1) == body
    ui.rows.take(3) == [
      [:frame, "Creating \"Port lane\" at #{REPO}", 0],
      [:spin, "Fetching #{REPO}#1 and its sub-issues", 1],
      [:spin, "Creating the issue at #{REPO}", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "new --blocked-by without a parent prefills Consumes alone and reads nothing before the create" do
    Given "a workspace and an issue to wait on"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, _root, issues = build_env(dir, ui: ui)
    issues.create(REPO, title: "Blocker", body: "# Blocker\n")

    When "creating a templated plan blocked by it"
    accessor.new_plan("Port lane", blank: false, org: false, blocked_by: ["1"])

    Then "Consumes holds the placeholder; Background and Out keep the bundle's guidance; the first spin is the create"
    body = issues.get(REPO, 2).body
    body.include?("#### Consumes\n\n- `<name>` — #{REPO}#1\n\n")
    body.include?(Dev::Plan::Templates.bundle_body[/^### Background\n.*?(?=^### )/m])
    body.include?(Dev::Plan::Templates.bundle_body[/^#### Out\n.*?(?=^#### )/m])
    ui.rows[1] == [:spin, "Creating the issue at #{REPO}", 1]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "new --org targets the configured org plans repo, scaffolding dev's bundle under a Target repos line" do
    Given "a workspace"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)

    When "creating an org-wide plan"
    accessor.new_plan("Org roadmap", blank: false, org: true)

    Then "the issue lands in the plans repo, the bundle under a Target repos line; the create is the first spin — " \
         "nothing of the plans repo's tree is read; the filename disambiguates"
    issues.get("d3mlabs/plans", 1).title == "Org roadmap"
    issues.get("d3mlabs/plans", 1).body.include?("Target repos:")
    issues.get("d3mlabs/plans", 1).body.include?("## Problem / Opportunity")
    issues.writes.none? { |write| write.first == :add_labels }
    ui.rows.find { |kind, _text, _depth| kind == :spin } == [:spin, "Creating the issue at d3mlabs/plans", 1]
    header, body = read_plan(root, "gh-plans-1-org-roadmap.plan.md")
    header.owner_repo == "d3mlabs/plans"
    body.include?("Target repos:")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "new --parent --blocked-by places the issue at creation: a native sub-issue of the parent, an edge to each blocker, " \
       "bare refs read in the target repo and full refs as given, all named in the confirmation" do
    Given "a workspace with a parent plan and a sibling already filed"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    issues.create(REPO, title: "Theme plan", body: "# Theme plan\n")
    issues.create(REPO, title: "Sibling", body: "# Sibling\n")

    When "creating a plan under the parent, blocked by the sibling and by an issue in another repo"
    accessor.new_plan("Port lane", blank: true, org: false, parent: "1", blocked_by: ["#2", "d3mlabs/dev#993"])

    Then "the issue exists and is linked locally as before; it was added under the parent by its id, each blocker became " \
         "an edge on it, no label was written, the frame spun each write, and the confirmation names the placement"
    issues.get(REPO, 3).title == "Port lane"
    read_plan(root, "gh-3-port-lane.plan.md").fetch(0).issue_ref == "#{REPO}#3"
    issues.sub_issue_adds == [["#{REPO}#1", 1003]]
    issues.blocked_by_adds == [["#{REPO}#3", "#{REPO}#2"], ["#{REPO}#3", "d3mlabs/dev#993"]]
    issues.writes.none? { |write| write.first == :add_labels }
    ui.rows == [
      [:frame, "Creating \"Port lane\" at #{REPO}", 0],
      [:spin, "Creating the issue at #{REPO}", 1],
      [:spin, "Adding it under #{REPO}#1", 1],
      [:spin, "Blocking it on #{REPO}#2", 1],
      [:spin, "Blocking it on d3mlabs/dev#993", 1],
      [:note, "{{v}} created #{REPO}#3 (https://github.com/#{REPO}/issues/3) — sub-issue of #{REPO}#1 — blocked by #{REPO}#2, d3mlabs/dev#993", 1],
      [:note, "plan file: #{root / ".cursor" / "plans" / "gh-3-port-lane.plan.md"}", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "new --org --parent reads a bare parent ref in the org plans repo" do
    Given "a workspace"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, _root, issues = build_env(dir)
    issues.create("d3mlabs/plans", title: "Org plan", body: "# Org plan\n")

    When "creating an org plan under it"
    accessor.new_plan("Org shard", blank: true, org: true, parent: "1", blocked_by: [])

    Then
    issues.sub_issue_adds == [["d3mlabs/plans#1", 1002]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "new --repo #{repo.inspect} files the issue in another target repo from this checkout: dev's template, its file prefix, a bare --parent read there (dev#1183)" do
    Given "a parent plan in the other repo"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    issues.create("d3mlabs/ai-flow", title: "Theme plan", body: "# Theme plan\n")

    When "creating a node there under the parent"
    accessor.new_plan("Re-homed node", blank: false, org: false, repo: repo, parent: "1", blocked_by: [])

    Then "the issue is ai-flow's, templated from dev's bundle without a Target repos line, parented to ai-flow#1, " \
         "and the plan file is prefixed with the repo; the parent read is the first spin"
    issues.get("d3mlabs/ai-flow", 2).title == "Re-homed node"
    issues.get("d3mlabs/ai-flow", 2).body.include?("## Problem / Opportunity")
    issues.get("d3mlabs/ai-flow", 2).body.lines.none? { |line| line.start_with?("Target repos:") }
    issues.sub_issue_adds == [["d3mlabs/ai-flow#1", 1002]]
    issues.writes.none? { |write| write.first == :add_labels }
    header, _body = read_plan(root, "gh-ai-flow-2-re-homed-node.plan.md")
    header.issue_ref == "d3mlabs/ai-flow#2"
    ui.rows.take(2) == [
      [:frame, "Creating \"Re-homed node\" at d3mlabs/ai-flow", 0],
      [:spin, "Fetching d3mlabs/ai-flow#1 and its sub-issues", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    repo
    "ai-flow"
    "d3mlabs/ai-flow"
  end

  test "new --org --repo is refused as one choice made twice, and nothing was created" do
    Given "a workspace"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, _root, issues = build_env(dir)

    When "creating with both"
    error = assert_raises(Dev::Plan::Accessor::UsageError) { accessor.new_plan("Plan", blank: true, org: true, repo: "ai-flow") }

    Then
    error.message.include?("--org and --repo are one choice")
    assert_raises(KeyError) { issues.get("d3mlabs/plans", 1) }.is_a?(KeyError)
    assert_raises(KeyError) { issues.get("d3mlabs/ai-flow", 1) }.is_a?(KeyError)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "new --repo with a malformed repo is a usage error naming the forms, and nothing was created" do
    Given "a workspace"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, _root, issues = build_env(dir)

    When "creating in a repo spelled in no known form"
    error = assert_raises(Dev::Plan::Accessor::UsageError) { accessor.new_plan("Plan", blank: true, org: false, repo: "a/b/c") }

    Then
    error.message.include?(Dev::Plan::IssueRef::REPO_FORMS)
    assert_raises(KeyError) { issues.get(REPO, 1) }.is_a?(KeyError)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "new with a malformed ref is a usage error, and nothing was created" do
    Given "a workspace"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, _root, issues = build_env(dir)

    When "creating with a ref in no known form"
    accessor.new_plan("Port lane", blank: true, org: false, parent: "d3mlabs/demo", blocked_by: [])

    Then
    raises Dev::Plan::Accessor::UsageError
    assert_raises(KeyError) { issues.get(REPO, 1) }.is_a?(KeyError)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a placement write the API refuses raises PlacementError naming the issue, which exists and is linked" do
    Given "a workspace whose API refuses placement writes"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    issues.create(REPO, title: "Theme plan", body: "# Theme plan\n")
    issues.refuse_placement!

    When "creating a plan under the parent"
    accessor.new_plan("Port lane", blank: true, org: false, parent: "1", blocked_by: [])

    Then "the error names the created issue and the failed write; the plan file is there to work from"
    error = raises Dev::Plan::Accessor::PlacementError
    error.message.include?("#{REPO}#2 is created and linked")
    error.message.include?("sub_issues")
    (root / ".cursor" / "plans" / "gh-2-port-lane.plan.md").file?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push publishes local edits and records the new sync point" do
    Given "a linked plan with local edits"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: false, org: false)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Carve system\n\nNew section.\n")
    ui.events.clear

    When "pushing"
    accessor.push(nil, org: false)

    Then "the issue body is updated and synced_at advances to the new updated_at; the verb frames the push, " \
         "spins the fetch, the reach (sections changed: are there nodes?) and the update (all gh), and ends on the one-line result"
    issues.get(REPO, 1).body == "# Carve system\n\nNew section.\n"
    new_header, _new_body = Dev::Plan::Header.split(path.read)
    new_header.synced_at == issues.get(REPO, 1).updated_at
    ui.rows == [
      [:frame, "Pushing #{path} to #{REPO}#1", 0],
      [:spin, "Fetching #{REPO}#1", 1],
      [:spin, "Reading #{REPO}#1's reach off GitHub", 1],
      [:spin, "Updating #{REPO}#1", 1],
      [:note, "{{v}} pushed #{path} to #{REPO}#1 (https://github.com/#{REPO}/issues/1)", 1],
      [:spin, "Checking #{REPO}#1", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # A templated body whose one Consumes entry has no backticked name — the
  # body `graph --check` fails.
  RED_BODY = FakePlanStore.templated_body(title: "Carve system", provides: ["`carve` — the verb"], consumes: ["the port — dev#1"])

  test "push prints the pushed body's check failures as notices after the update, in `graph --check`'s words, and the push stands" do
    Given "a linked plan whose local edit makes a Consumes entry prose"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: true, org: false)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + RED_BODY)
    ui.events.clear

    When "pushing"
    accessor.push(nil, org: false)

    Then "the body is on GitHub, and the check — read off GitHub after the update — reports the failure and its count, refusing nothing"
    issues.get(REPO, 1).body == RED_BODY.rstrip + "\n"
    ui.rows.drop(ui.rows.index([:spin, "Updating #{REPO}#1", 1])) == [
      [:spin, "Updating #{REPO}#1", 1],
      [:note, "{{v}} pushed #{path} to #{REPO}#1 (https://github.com/#{REPO}/issues/1)", 1],
      [:spin, "Checking #{REPO}#1", 1],
      [:note, "{{x}} failure: demo#1 Consumes entry \"the port — dev#1\" has no leading `name` — write it as `name` — <ref>", 1],
      [:note, "{{!}} #{REPO}#1: 1 check failure — the plan does not build until fixed", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push adds the blocked_by edge a Consumes names and the issue lacks, then checks with it in place" do
    Given "a linked plan whose local edit consumes `port` from #2, an issue providing it, with no edge between them"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: true, org: false)
    issues.create(REPO, title: "The port", body: FakePlanStore.templated_body(title: "The port", provides: ["`port` — the port"]))
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + FakePlanStore.templated_body(title: "Carve system", provides: ["`carve` — the verb"], consumes: ["`port` — #2"]))
    ui.events.clear

    When "pushing"
    accessor.push(nil, org: false)

    Then "the edge is written once, named in the result, and the check that follows is clean"
    issues.blocked_by_adds == [["#{REPO}#1", "#{REPO}#2"]]
    ui.rows.drop(ui.rows.index([:spin, "Updating #{REPO}#1", 1])) == [
      [:spin, "Updating #{REPO}#1", 1],
      [:spin, "Reading #{REPO}#1's edges", 1],
      [:spin, "Blocking it on #{REPO}#2", 1],
      [:note, "{{v}} pushed #{path} to #{REPO}#1 (https://github.com/#{REPO}/issues/1) — blocked by #{REPO}#2", 1],
      [:spin, "Checking #{REPO}#1", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push adds no edge a Consumes already rides" do
    Given "the same plan pushed once, then pushed again with a prose change"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Carve system", blank: true, org: false)
    issues.create(REPO, title: "The port", body: FakePlanStore.templated_body(title: "The port", provides: ["`port` — the port"]))
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + FakePlanStore.templated_body(title: "Carve system", provides: ["`carve` — the verb"], consumes: ["`port` — #2"]))
    accessor.push(nil, org: false)
    header, body = Dev::Plan::Header.split(path.read)
    path.write(header.render + body.sub("Why.", "Why not."))

    When
    accessor.push(nil, org: false)

    Then
    issues.blocked_by_adds == [["#{REPO}#1", "#{REPO}#2"]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a second push after a first whose body ended in blank lines finds the remote unchanged" do
    Given "a linked plan pushed with trailing blank lines, then edited"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Carve system", blank: true, org: false)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Carve system\n\nFirst.\n\n\n")
    accessor.push(nil, org: false)
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Carve system\n\nSecond.\n")

    When
    accessor.push(nil, org: false)

    Then "the issue carries the edit; nothing read as a remote change"
    issues.get(REPO, 1).body == "# Carve system\n\nSecond.\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push --org checks the org plan's reach the same way" do
    Given "a linked org plan whose local edit makes a Consumes entry prose"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, _issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: true, org: true)
    path = root / ".cursor" / "plans" / "gh-plans-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + RED_BODY)
    ui.events.clear

    When "pushing by number with --org"
    accessor.push("1", org: true)

    Then
    ui.rows.last(3) == [
      [:spin, "Checking d3mlabs/plans#1", 1],
      [:note, "{{x}} failure: plans#1 Consumes entry \"the port — dev#1\" has no leading `name` — write it as `name` — <ref>", 1],
      [:note, "{{!}} d3mlabs/plans#1: 1 check failure — the plan does not build until fixed", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push with nothing to publish re-records the sync point and says the issue is in sync" do
    Given "a linked plan untouched since it was created"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, _root, issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: true, org: false)
    ui.events.clear

    When "pushing"
    accessor.push(nil, org: false)

    Then "one fetch, no update, the in-sync line"
    issues.get(REPO, 1).body == "# Carve system\n"
    ui.rows.drop(1) == [
      [:spin, "Fetching #{REPO}#1", 1],
      [:note, "{{v}} #{REPO}#1 is already in sync.", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push renames the issue when the plan's H1 title changed" do
    Given "a linked plan whose H1 was edited"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Old title", blank: false, org: false)
    path = root / ".cursor" / "plans" / "gh-1-old-title.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# New title\n")

    When "pushing"
    accessor.push(nil, org: false)

    Then
    issues.get(REPO, 1).title == "New title"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push by issue number resolves the linked plan like pull does" do
    Given "two linked plans with local edits on the first"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Carve system", blank: true, org: false)
    accessor.new_plan("Second plan", blank: true, org: false)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Carve system\n\nNew section.\n")

    When "pushing by number"
    accessor.push("1", org: false)

    Then "the right issue is updated even though the workspace holds several plans"
    issues.get(REPO, 1).body == "# Carve system\n\nNew section.\n"
    issues.get(REPO, 2).body == "# Second plan\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push by number with --org resolves against the org plans repo" do
    Given "a linked org plan with local edits"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Org roadmap", blank: false, org: true)
    path = root / ".cursor" / "plans" / "gh-plans-1-org-roadmap.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Org roadmap\n\nScoped.\n")

    When "pushing by number with --org"
    accessor.push("1", org: true)

    Then
    issues.get("d3mlabs/plans", 1).body == "# Org roadmap\n\nScoped.\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push by a number with no linked plan errors with pull-first guidance naming the full ref (dev#1183)" do
    Given "a workspace holding only another repo's issue of that number"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, _root, issues = build_env(dir)
    issues.create("d3mlabs/ai-flow", title: "Re-homed node", body: "# Re-homed node\n")
    accessor.pull("ai-flow#1", merge: false, org: false)

    When "pushing by the bare number"
    error = assert_raises(Dev::Plan::Accessor::UsageError) { accessor.push("1", org: false) }

    Then "the bare number is this repo's, and the hint spells the ref in full so the reader sees which repo was meant"
    error.message == "no linked plan for #{REPO}#1 — run `dev plan pull #{REPO}#1` first."

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push <ref> in the #{form} form finds the linked plan of another repo by its repo and number (dev#1183)" do
    Given "a node of another target repo pulled into this checkout, then edited"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    issues.create("d3mlabs/ai-flow", title: "Re-homed node", body: "# Re-homed node\n")
    accessor.pull("ai-flow#1", merge: false, org: false)
    path = root / ".cursor" / "plans" / "gh-ai-flow-1-re-homed-node.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Re-homed node\n\nFrom the dev checkout.\n")

    When "pushing by ref"
    accessor.push(ref, org: false)

    Then
    issues.get("d3mlabs/ai-flow", 1).body == "# Re-homed node\n\nFrom the dev checkout.\n"

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    form           | ref
    "repo#n"       | "ai-flow#1"
    "owner/repo#n" | "d3mlabs/ai-flow#1"
    "URL"          | "https://github.com/d3mlabs/ai-flow/issues/1"
  end

  test "pull refuses a malformed ref with the forms it takes, before anything is fetched" do
    Given "a workspace"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, _root, _issues = build_env(dir, ui: ui)

    When "pulling a ref in no known form"
    error = assert_raises(Dev::Plan::Accessor::UsageError) { accessor.pull("d3mlabs/demo", merge: false, org: false) }

    Then
    error.message.include?(Dev::Plan::IssueRef::FORMS)
    ui.rows.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull <ref> in the #{form} form pulls a node of another target repo into a file named by its repo (dev#1183)" do
    Given "an issue in another repo of the org, and the checkout standing in #{REPO}"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    issues.create("d3mlabs/ai-flow", title: "Re-homed node", body: "# Re-homed node\n")

    When "pulling it by ref"
    accessor.pull(ref, merge: false, org: false)

    Then "the file carries the repo in its name and the full ref in its header; the frame names the ref"
    path = root / ".cursor" / "plans" / "gh-ai-flow-1-re-homed-node.plan.md"
    header, body = read_plan(root, "gh-ai-flow-1-re-homed-node.plan.md")
    header.issue_ref == "d3mlabs/ai-flow#1"
    body == "# Re-homed node\n"
    ui.rows == [
      [:frame, "Pulling d3mlabs/ai-flow#1", 0],
      [:spin, "Fetching d3mlabs/ai-flow#1", 1],
      [:note, "{{v}} pulled d3mlabs/ai-flow#1 into #{path}", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    form           | ref
    "repo#n"       | "ai-flow#1"
    "owner/repo#n" | "d3mlabs/ai-flow#1"
    "URL"          | "https://github.com/d3mlabs/ai-flow/issues/1"
  end

  test "pull of the same number from two repos writes two files — plan_path names the file by the ref's repo (dev#1183 tripwire)" do
    Given "issue 1 in this repo and issue 1 in another"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    issues.create(REPO, title: "Ours", body: "# Ours\n")
    issues.create("d3mlabs/ai-flow", title: "Theirs", body: "# Theirs\n")

    When "pulling both, and the other repo's again"
    accessor.pull("1", merge: false, org: false)
    accessor.pull("ai-flow#1", merge: false, org: false)
    accessor.pull("ai-flow#1", merge: false, org: false)

    Then "neither clobbers the other, and a second pull finds its own file rather than writing a third"
    read_plan(root, "gh-1-ours.plan.md").fetch(0).issue_ref == "#{REPO}#1"
    read_plan(root, "gh-ai-flow-1-theirs.plan.md").fetch(0).issue_ref == "d3mlabs/ai-flow#1"
    (root / ".cursor" / "plans").glob("*.plan.md").size == 2

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull <n> --org is unchanged: the bare number is the org plans repo's, and the merge hint names the full ref" do
    Given "an org plan pulled once, then edited on both sides"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    issues.create("d3mlabs/plans", title: "Org plan", body: "# Org plan\n")
    accessor.pull("1", merge: false, org: true)
    path = root / ".cursor" / "plans" / "gh-plans-1-org-plan.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Org plan\n\nLocal.\n")
    issues.edit_remotely("d3mlabs/plans", 1, body: "# Org plan\n\nRemote.\n")

    When "pulling again without --merge"
    error = assert_raises(RuntimeError) { accessor.pull("1", merge: false, org: true) }

    Then "the org plan was the one pulled, and the way out is spelled as a ref that works from any checkout"
    read_plan(root, "gh-plans-1-org-plan.plan.md").fetch(0).issue_ref == "d3mlabs/plans#1"
    error.message == "both #{path} and d3mlabs/plans#1 changed since the last sync — run `dev plan pull d3mlabs/plans#1 --merge`."

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push refuses when the remote body changed since the last sync" do
    Given "a linked plan whose issue was edited remotely"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Carve system", blank: false, org: false)
    issues.edit_remotely(REPO, 1, body: "# Carve system\n\nRemote addition.\n")
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Carve system\n\nLocal addition.\n")

    When "pushing"
    accessor.push(nil, org: false)

    Then "the guard rejects the clobber"
    raises RuntimeError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The body of a plan with nodes, as synced: what the nodes' specs were
  # written against. Its decision and rollout are what the drift tests edit.
  DRIFT_SYNCED = <<~MARKDOWN
    # Graph verb

    ## Tech design

    ### TL;DR

    One paragraph of the whole.

    ### Key decisions

    #### Decision: one store

    **Recommendation: one.**

    ### Rollout

    Merge.

    ## Open questions

    None.
  MARKDOWN

  # A linked plan at REPO#1 whose two open nodes (REPO#2 linking the
  # decision, REPO#3 linking the rollout) the store shows, the plan's
  # runs read from the given fake. Returns [accessor, path, issues].
  def build_drift_env(dir, ui:, runs:, plan_labels: [])
    project = File.join(dir, "repo")
    FileUtils.mkdir_p(project)
    FileUtils.mkdir_p(File.join(project, ".git"))
    root = Pathname.new(project)
    issues = FakePlanIssues.new
    issues.create(REPO, title: "Graph verb", body: DRIFT_SYNCED)
    store = FakePlanStore.new
      .add("#{REPO}#1", title: "Graph verb", body: DRIFT_SYNCED, labels: plan_labels)
      .add("#{REPO}#2", title: "The store", parent: "#{REPO}#1",
        body: "# The store\n\n## Background\n\n- https://github.com/#{REPO}/issues/1#decision-one-store\n")
      .add("#{REPO}#3", title: "The label", parent: "#{REPO}#1",
        body: "# The label\n\n## Background\n\n- https://github.com/#{REPO}/issues/1#rollout\n")
    accessor = Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: root, ui: ui, issues: issues, settings: FakePlanSettings.new,
      merge_base: Dev::Plan::MergeBase.new(state_dir: File.join(dir, "state")),
      host_service: NoopHostService.new, store: store, runs: runs,
    )
    draft = root / ".cursor" / "plans" / "draft.plan.md"
    FileUtils.mkdir_p(draft.dirname)
    draft.write(DRIFT_SYNCED)
    accessor.link("1", file: draft.to_s, org: false)
    ui.events.clear
    [accessor, root / ".cursor" / "plans" / "gh-1-graph-verb.plan.md", issues]
  end

  def edit_plan(path, from, to)
    header, body = Dev::Plan::Header.split(path.read)
    path.write(header.render + body.sub(from, to))
  end

  def in_flight_run
    Dev::Plan::Run.new(status: Dev::Plan::Run::Status::InProgress, outcome: nil, url: "https://github.com/#{REPO}/actions/runs/7")
  end

  test "push reports the nodes an edited decision reaches — the linking node by its link, every open node through Key decisions — and names `dev plan split` as the remedy" do
    Given "a plan whose nodes are not dispatched"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    runs = FakePlanRuns.new
    accessor, path, issues = build_drift_env(dir, ui: ui, runs: runs)
    edit_plan(path, "**Recommendation: one.**", "**Recommendation: two.**")

    When
    accessor.push(nil, org: false)

    Then "the body is pushed, the report between the fetch and the update, the runs read for the affected nodes alone"
    issues.get(REPO, 1).body.include?("**Recommendation: two.**")
    runs.asked == [[Dev::Plan::IssueRef.new(owner_repo: REPO, number: 2), Dev::Plan::IssueRef.new(owner_repo: REPO, number: 3)]]
    ui.rows == [
      [:frame, "Pushing #{path} to #{REPO}#1", 0],
      [:spin, "Fetching #{REPO}#1", 1],
      [:spin, "Reading #{REPO}#1's reach off GitHub", 1],
      [:spin, "Reading the affected nodes' runs off GitHub", 1],
      [:note, "{{i}} demo#2 (ready) links #key-decisions, #decision-one-store — changed by this push", 1],
      [:note, "{{i}} demo#3 (ready) links #key-decisions — changed by this push", 1],
      [:note, "{{i}} re-run `dev plan split #{REPO}#1` to bring the affected nodes' specs along.", 1],
      [:spin, "Updating #{REPO}#1", 1],
      [:note, "{{v}} pushed #{path} to #{REPO}#1 (https://github.com/#{REPO}/issues/1)", 1],
      [:spin, "Checking #{REPO}#1", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push of an edit to a section no node links reports nothing and reads no runs" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    runs = FakePlanRuns.new.seed(Dev::Plan::IssueRef.new(owner_repo: REPO, number: 2), in_flight_run)
    accessor, path, issues = build_drift_env(dir, ui: ui, runs: runs)
    edit_plan(path, "None.", "One: who flips the label?")

    When
    accessor.push(nil, org: false)

    Then
    issues.get(REPO, 1).body.include?("One: who flips the label?")
    runs.asked == []
    ui.rows.map(&:first) == [:frame, :spin, :spin, :spin, :note, :spin]
    ui.rows.none? { |row| row[1].include?("changed by this push") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push refuses, naming the node, when an affected node's run is in flight; the body stays" do
    Given "a run in progress on the node linking the decision"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    runs = FakePlanRuns.new.seed(Dev::Plan::IssueRef.new(owner_repo: REPO, number: 2), in_flight_run)
    accessor, path, issues = build_drift_env(dir, ui: RecordingUi.new, runs: runs)
    edit_plan(path, "**Recommendation: one.**", "**Recommendation: two.**")

    When
    accessor.push(nil, org: false)

    Then
    error = raises(Dev::Plan::Accessor::AffectedNodeInFlightError)
    error.message.include?("demo#2 is dispatched or running against the previous body")
    error.message.include?("--force")
    issues.get(REPO, 1).body == DRIFT_SYNCED

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push --force pushes under an in-flight run and says the node built against the previous body" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    runs = FakePlanRuns.new.seed(Dev::Plan::IssueRef.new(owner_repo: REPO, number: 2), in_flight_run)
    accessor, path, issues = build_drift_env(dir, ui: ui, runs: runs)
    edit_plan(path, "**Recommendation: one.**", "**Recommendation: two.**")

    When
    accessor.push(nil, org: false, force: true)

    Then
    issues.get(REPO, 1).body.include?("**Recommendation: two.**")
    ui.rows.include?([:note, "{{i}} demo#2 (running) links #key-decisions, #decision-one-store — changed by this push", 1])
    ui.rows.include?([:note, "{{!}} demo#2 built against the previous body (the PR's `parent-synced-at` stamp names it).", 1])

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push reports without refusing once the affected node's run completed" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    completed = Dev::Plan::Run.new(status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Success, url: "u")
    runs = FakePlanRuns.new.seed(Dev::Plan::IssueRef.new(owner_repo: REPO, number: 2), completed)
    accessor, path, issues = build_drift_env(dir, ui: ui, runs: runs)
    edit_plan(path, "**Recommendation: one.**", "**Recommendation: two.**")

    When
    accessor.push(nil, org: false)

    Then "the node's pass succeeded with no mark read yet — unmarked, not a pass in flight"
    issues.get(REPO, 1).body.include?("**Recommendation: two.**")
    ui.rows.include?([:note, "{{i}} demo#2 (unmarked) links #key-decisions, #decision-one-store — changed by this push", 1])
    ui.rows.none? { |row| row[1].include?("previous body") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push of a held plan is never refused, whatever its nodes' runs show" do
    Given "a held plan with a run in flight on an affected node"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    runs = FakePlanRuns.new.seed(Dev::Plan::IssueRef.new(owner_repo: REPO, number: 2), in_flight_run)
    accessor, path, issues = build_drift_env(dir, ui: ui, runs: runs, plan_labels: [Dev::Plan::Node::HELD_LABEL])
    edit_plan(path, "**Recommendation: one.**", "**Recommendation: two.**")

    When
    accessor.push(nil, org: false)

    Then
    issues.get(REPO, 1).body.include?("**Recommendation: two.**")
    ui.rows.include?([:note, "{{i}} #{REPO}#1 is held; pushing over demo#2.", 1])

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull overwrites a clean local copy with remote edits" do
    Given "a clean linked plan whose issue moved ahead"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: false, org: false)
    issues.edit_remotely(REPO, 1, body: "# Carve system\n\nRemote addition.\n")
    ui.events.clear

    When "pulling"
    accessor.pull("1", merge: false, org: false)

    Then "the local body matches the remote and synced_at advances; the frame holds the fetch and the result"
    header, body = read_plan(root, "gh-1-carve-system.plan.md")
    body == "# Carve system\n\nRemote addition.\n"
    header.synced_at == issues.get(REPO, 1).updated_at
    ui.rows == [
      [:frame, "Pulling #{REPO}#1", 0],
      [:spin, "Fetching #{REPO}#1", 1],
      [:note, "{{v}} pulled #{REPO}#1 into #{root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"}", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull of a clean copy whose issue did not move says it is up to date" do
    Given "a clean linked plan, remote untouched"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, _issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: true, org: false)
    ui.events.clear

    When "pulling"
    accessor.pull("1", merge: false, org: false)

    Then
    ui.rows.last == [:note, "{{v}} #{root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"} is already up to date.", 1]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull of a copy that is ahead leaves it and points at push" do
    Given "a linked plan with local edits, remote untouched"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, _issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: true, org: false)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Carve system\n\nLocal addition.\n")
    ui.events.clear

    When "pulling"
    accessor.pull("1", merge: false, org: false)

    Then "the local edits stand and the note says why nothing was pulled"
    Dev::Plan::Content.parse(path.read).body == "# Carve system\n\nLocal addition.\n"
    ui.rows.last == [:note, "local plan is ahead of #{REPO}#1 — nothing to pull. Run `dev plan push`.", 1]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # A second checkout on the same machine: its own project root, the same
  # issues and the same merge-base state dir — what two worktrees share.
  def build_sibling_checkout(dir, issues, ui: RecordingUi.new)
    project = File.join(dir, "sibling")
    FileUtils.mkdir_p(project)
    FileUtils.mkdir_p(File.join(project, ".git"))
    root = Pathname.new(project)
    accessor = Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: root,
      ui: ui,
      issues: issues,
      settings: FakePlanSettings.new,
      merge_base: Dev::Plan::MergeBase.new(state_dir: File.join(dir, "state")),
      host_service: NoopHostService.new,
      store: IssuesPlanStore.new(issues),
    )
    [accessor, root]
  end

  test "pull into a checkout another checkout's push left behind overwrites it" do
    Given "two checkouts on one machine holding the same plan; the second pushed an edit"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: true, org: false)
    sibling, sibling_root = build_sibling_checkout(dir, issues)
    sibling.pull("1", merge: false, org: false)
    sibling_path = sibling_root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(sibling_path.read)
    sibling_path.write(header.render + "# Carve system\n\nPushed from the sibling.\n")
    sibling.push(sibling_path.to_s, org: false)
    ui.events.clear

    When "the first checkout pulls"
    accessor.pull("1", merge: false, org: false)

    Then "its copy is behind, not ahead: the pushed body lands"
    _header, body = read_plan(root, "gh-1-carve-system.plan.md")
    body == "# Carve system\n\nPushed from the sibling.\n"
    ui.rows.last == [:note, "{{v}} pulled #{REPO}#1 into #{root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"}", 1]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push from a checkout another checkout's push left behind is refused" do
    Given "two checkouts on one machine holding the same plan; the second pushed an edit"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Carve system", blank: true, org: false)
    sibling, sibling_root = build_sibling_checkout(dir, issues)
    sibling.pull("1", merge: false, org: false)
    sibling_path = sibling_root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(sibling_path.read)
    sibling_path.write(header.render + "# Carve system\n\nPushed from the sibling.\n")
    sibling.push(sibling_path.to_s, org: false)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Carve system\n\nStale edit.\n")

    When "the first checkout pushes"
    error = assert_raises(RuntimeError) { accessor.push(path.to_s, org: false) }

    Then "the push is refused and the sibling's body stands"
    error.message.include?("changed since the last sync")
    issues.get(REPO, 1).body.include?("Pushed from the sibling.")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull creates the local plan when none exists (load issue as plan)" do
    Given "an issue with no local copy"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    issues.create(REPO, title: "Remote-born plan", body: "# Remote-born plan\n")

    When "pulling it"
    accessor.pull("1", merge: false, org: false)

    Then "a linked plan file materializes, and the result names it — the line an agent opens"
    header, body = read_plan(root, "gh-1-remote-born-plan.plan.md")
    header.issue_ref == "#{REPO}#1"
    body == "# Remote-born plan\n"
    ui.rows.last == [:note, "{{v}} pulled #{REPO}#1 into #{root / ".cursor" / "plans" / "gh-1-remote-born-plan.plan.md"}", 1]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The instant a pull reads the store at, as `read_at` records it.
  READ_AT = Time.utc(2026, 12, 29, 3, 20, 14)

  # A workspace whose store carries every kind of fact about the issue
  # the fake API holds (plans#137): what `pull` writes under `store:`.
  # Returns [accessor, root, issues, store].
  def build_store_env(dir, ui: RecordingUi.new)
    project = File.join(dir, "repo")
    FileUtils.mkdir_p(project)
    FileUtils.mkdir_p(File.join(project, ".git"))
    root = Pathname.new(project)
    issues = FakePlanIssues.new
    issues.create(REPO, title: "Carve system", body: "# Carve system\n\nProse.\n")
    store = FakePlanStore.new
      .add("#{REPO}#1", title: "Carve system", body: "# Carve system\n\nProse.\n", parent: "d3mlabs/plans#9", blocked_by: ["#{REPO}#2"],
        labels: ["held"], assignees: ["jpduchesne"], author: "JPDuchesne", updated_at: "2026-12-29T03:12:00Z",
        pull_request: PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/40", head: "ai/1-carve"))
      .add("#{REPO}#3", title: "Chunk streaming", parent: "#{REPO}#1")
    accessor = Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: root, ui: ui, issues: issues, settings: FakePlanSettings.new,
      merge_base: Dev::Plan::MergeBase.new(state_dir: File.join(dir, "state")), host_service: NoopHostService.new,
      store: store, clock: -> { READ_AT },
    )
    [accessor, root, issues, store]
  end

  test "pull writes the store's facts under `store:` in the header, read from the store's node; push sends the body alone (plans#137)" do
    Given "an issue the store reads with a parent, a blocker, labels, an assignee, a PR and a sub-issue"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues, store = build_store_env(dir)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    plan_ref = Dev::Plan::IssueRef.new(owner_repo: REPO, number: 1)

    When "pulling, then editing the body and pushing"
    accessor.pull("1", merge: false, org: false)
    pulled = path.read
    header = Dev::Plan::Content.parse(pulled).header
    accessor.push(path.to_s, org: false) # the body unchanged: the sync point is re-recorded
    plan = Dev::Plan::Content.parse(path.read)
    path.write(plan.with_body(plan.body + "\nLocal addition.\n").render)
    accessor.push(path.to_s, org: false)

    Then "the block follows synced_at and is the store's node whole — sub_issues as refs, read_at the clock's; the issue body never saw a header line"
    pulled.start_with?("<!-- ai-flow\nissue: #{REPO}#1\nsynced_at: #{header.synced_at}\nstore:\n  read_at: \"2026-12-29T03:20:14Z\"\n")
    header.store == Dev::Plan::NodeFacts.of(store.fetch(plan_ref).root, sub_issues: [Dev::Plan::IssueRef.new(owner_repo: REPO, number: 3)], read_at: "2026-12-29T03:20:14Z")
    header.store.labels == ["held"]
    header.store.parent.to_s == "d3mlabs/plans#9"
    header.store.blocked_by.map(&:to_s) == ["#{REPO}#2"]
    header.store.pull_request.url == "https://github.com/#{REPO}/pull/40"
    header.store.author == "JPDuchesne"
    header.store.updated_at == "2026-12-29T03:12:00Z"
    issues.get(REPO, 1).body == "# Carve system\n\nProse.\n\nLocal addition.\n"
    %w[ai-flow store: read_at synced_at].none? { |fact| issues.get(REPO, 1).body.include?(fact) }
    Dev::Plan::Content.parse(path.read).header.store == header.store
    Dev::Plan::Content.parse(path.read).header.synced_at == issues.get(REPO, 1).updated_at
    Dir.children(path.dirname) == ["gh-1-carve-system.plan.md"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a `store:` block edited by hand is overwritten whole by the next pull, the body untouched — on a clean copy and on one that is ahead" do
    Given "a pulled plan whose header was hand-edited, and the store moved on"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, _issues, store = build_store_env(dir, ui: ui)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    plan_ref = Dev::Plan::IssueRef.new(owner_repo: REPO, number: 1)
    accessor.pull("1", merge: false, org: false)
    synced_at = Dev::Plan::Content.parse(path.read).header.synced_at
    hand_edit = ->(body) { path.write(path.read.sub("  labels: [held]\n", "  labels: [held, by-hand]\n  mine: true\n").sub("# Carve system\n\nProse.\n", body)) }
    store.add("#{REPO}#1", title: "Carve system", body: "# Carve system\n\nProse.\n", parent: "d3mlabs/plans#9", labels: [])
    fresh = Dev::Plan::NodeFacts.of(store.fetch(plan_ref).root, sub_issues: [Dev::Plan::IssueRef.new(owner_repo: REPO, number: 3)], read_at: "2026-12-29T03:20:14Z")

    When "pulling over the hand edit with a clean body, then again with a body that is ahead"
    hand_edit.call("# Carve system\n\nProse.\n")
    accessor.pull("1", merge: false, org: false)
    clean = Dev::Plan::Content.parse(path.read)
    hand_edit.call("# Carve system\n\nProse.\n\nAhead.\n")
    ui.events.clear
    accessor.pull("1", merge: false, org: false)
    ahead = Dev::Plan::Content.parse(path.read)

    Then "both headers are the store's facts as just read, under the sync point the guard had; each body is as the guard left it"
    clean.header.store == fresh
    clean.body == "# Carve system\n\nProse.\n"
    ahead.header.store == fresh
    ahead.header.synced_at == synced_at
    ahead.body == "# Carve system\n\nProse.\n\nAhead.\n"
    !path.read.include?("by-hand")
    ui.rows.last == [:note, "local plan is ahead of #{REPO}#1 — nothing to pull. Run `dev plan push`.", 1]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # ai-flow#200: after /split --apply the decomposition lives only in
  # GitHub (sub-issues, blocked-by edges, assignees). pull renders it into
  # the local file as a read-only layer; the body that syncs never holds it.
  test "pull renders the issue's sub-issues under the body, read-only; push sends the body alone" do
    Given "a linked plan whose issue has been split, with local edits to push afterwards"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Carve system", blank: true, org: false)
    issues.seed_sub_issue(REPO, 1, ref: "#{REPO}#2", title: "Chunk streaming")
    issues.seed_sub_issue(REPO, 1, ref: "#{REPO}#3", title: "Grant the bot read", assignees: ["jpduchesne"], blocked_by: ["#{REPO}#2"])
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"

    When "pulling, then editing the body and pushing"
    accessor.pull("1", merge: false, org: false)
    pulled = path.read
    plan = Dev::Plan::Content.parse(pulled)
    path.write(plan.with_body(plan.body + "\nLocal addition.\n").render)
    accessor.push(path.to_s, org: false)

    Then "the file ends in the rendered section, the parsed body excludes it, and the issue body never saw it"
    pulled.end_with?(<<~MARKDOWN)

      #{Dev::Plan::SubIssues::MARKER}
      ## Sub-issues (2 open, 0 closed)

      - [ ] #{REPO}#2 Chunk streaming
      - [ ] #{REPO}#3 Grant the bot read — @jpduchesne — blocked by #{REPO}#2
    MARKDOWN
    plan.body == "# Carve system\n"
    issues.get(REPO, 1).body == "# Carve system\n\nLocal addition.\n"
    !issues.get(REPO, 1).body.include?("Sub-issues")
    path.read.include?(Dev::Plan::SubIssues::MARKER)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull refreshes the render — a sub-issue closed by hand shows on the next pull with no body change" do
    Given "a pulled plan whose sub-issue then closes, the issue body untouched"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: true, org: false)
    issues.seed_sub_issue(REPO, 1, ref: "#{REPO}#2", title: "Chunk streaming")
    accessor.pull("1", merge: false, org: false)
    issues.sub_issues(REPO, 1).fetch(0).state = "closed"
    ui.events.clear

    When "pulling again"
    accessor.pull("1", merge: false, org: false)

    Then "the render shows it closed, and the note still says the body is up to date"
    (root / ".cursor" / "plans" / "gh-1-carve-system.plan.md").read.include?("- [x] #{REPO}#2 Chunk streaming")
    ui.rows.last == [:note, "{{v}} #{root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"} is already up to date.", 1]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull --merge keeps the render under the merged body" do
    Given "a diverged, split plan"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Carve system", blank: false, org: false)
    issues.seed_sub_issue(REPO, 1, ref: "#{REPO}#2", title: "Chunk streaming")
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    original = Dev::Plan::Content.parse(path.read)
    path.write(original.with_body(original.body.sub("# Carve system", "# Carve system\n\nLocal first line.")).render)
    issues.edit_remotely(REPO, 1, body: original.body + "\nRemote last line.\n")

    When "pulling with --merge"
    accessor.pull("1", merge: true, org: false)

    Then "the merged body holds both edits and the render follows it"
    merged = Dev::Plan::Content.parse(path.read)
    merged.body.include?("Local first line.")
    merged.body.include?("Remote last line.")
    !merged.body.include?("Sub-issues")
    merged.sub_issues.include?("- [ ] #{REPO}#2 Chunk streaming")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull without --merge refuses when both sides changed" do
    Given "a diverged plan"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Carve system", blank: false, org: false)
    issues.edit_remotely(REPO, 1, body: "# Carve system\n\nRemote addition.\n")
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Carve system\n\nLocal addition.\n")

    When "pulling without --merge"
    accessor.pull("1", merge: false, org: false)

    Then
    raises RuntimeError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull with no record of the last sync refuses when the local body differs from the issue, and leaves the file" do
    Given "a linked plan with local edits whose sync record is gone"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, _issues = build_env(dir)
    accessor.new_plan("Carve system", blank: true, org: false)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Carve system\n\nLocal addition.\n")
    FileUtils.rm_rf(File.join(dir, "state"))

    When "pulling without --merge"
    error = assert_raises(RuntimeError) { accessor.pull("1", merge: false, org: false) }

    Then "refused, naming both ways out; the local body stands"
    error.message == "no record of #{path}'s last sync, and its body differs from #{REPO}#1 — " \
      "`dev plan pull #{REPO}#1 --merge` keeps the local body over the issue's (then `dev plan push` publishes it), " \
      "or delete the file to take the issue's body."
    Dev::Plan::Content.parse(path.read).body == "# Carve system\n\nLocal addition.\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull --merge with no record of the last sync keeps the local body and records the issue as the sync point" do
    Given "a linked plan with local edits whose sync record is gone, the issue moved meanwhile"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: true, org: false)
    issues.edit_remotely(REPO, 1, body: "# Carve system\n\nRemote addition.\n")
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Carve system\n\nLocal addition.\n")
    FileUtils.rm_rf(File.join(dir, "state"))
    ui.events.clear

    When "pulling with --merge, then pushing"
    accessor.pull("1", merge: true, org: false)
    ahead = accessor.send(:sync_state, T.must(Dev::Plan::Content.parse(path.read).header), Dev::Plan::Content.parse(path.read).body, "# Carve system\n\nRemote addition.\n")
    accessor.push(path.to_s, org: false)

    Then "the local body stood, read as ahead, and the push published it"
    ui.rows.include?([:note, "{{v}} merged #{REPO}#1 into #{path} — run `dev plan push` to publish.", 1])
    ahead == "ahead"
    issues.get(REPO, 1).body == "# Carve system\n\nLocal addition.\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull with no record of the last sync and a body equal to the issue's records the sync and says it is up to date" do
    Given "a clean linked plan whose sync record is gone"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, _issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: true, org: false)
    FileUtils.rm_rf(File.join(dir, "state"))
    ui.events.clear

    When "pulling"
    accessor.pull("1", merge: false, org: false)

    Then
    ui.rows.last == [:note, "{{v}} #{root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"} is already up to date.", 1]
    Dir.exist?(File.join(dir, "state"))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull --merge integrates non-overlapping edits from both sides" do
    Given "a diverged plan with non-overlapping edits"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    base = "# Plan\n\nalpha\n\none\ntwo\nthree\nfour\n\nomega\n"
    issues.create(REPO, title: "Plan", body: "#{base}\n")
    accessor.pull("1", merge: false, org: false)
    issues.edit_remotely(REPO, 1, body: "#{base.sub("omega", "omega REMOTE")}\n")
    path = root / ".cursor" / "plans" / "gh-1-plan.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + base.sub("alpha", "alpha LOCAL"))
    ui.events.clear

    When "pulling with --merge, then pushing the merged result"
    accessor.pull("1", merge: true, org: false)
    accessor.push(nil, org: false)

    Then "both edits are in the issue; the merge (git, captured) spun inside the pull's frame and its result points at push"
    issues.get(REPO, 1).body == base.sub("alpha", "alpha LOCAL").sub("omega", "omega REMOTE")
    ui.rows.take(4) == [
      [:frame, "Pulling #{REPO}#1", 0],
      [:spin, "Fetching #{REPO}#1", 1],
      [:spin, "Merging #{REPO}#1 into #{path}", 1],
      [:note, "{{v}} merged #{REPO}#1 into #{path} — run `dev plan push` to publish.", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push refuses while the file holds unresolved conflict markers" do
    Given "a merge that conflicted"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    accessor.new_plan("Plan", blank: false, org: false)
    issues.edit_remotely(REPO, 1, body: "# Plan remote\n")
    path = root / ".cursor" / "plans" / "gh-1-plan.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Plan local\n")
    accessor.pull("1", merge: true, org: false)

    When "pushing without resolving the markers"
    accessor.push(nil, org: false)

    Then "the refusal, after the merge's own result had flagged the conflicts"
    raises RuntimeError
    ui.rows.last == [:note, "{{x}} merged with conflicts — resolve the markers in #{path}, then run `dev plan push`.", 1]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "link <n> attaches an existing draft to an issue, keeping local content" do
    Given "an unlinked draft and an existing issue"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    issues.create(REPO, title: "Existing issue", body: "# Existing issue\n")
    draft = root / ".cursor" / "plans" / "draft.plan.md"
    FileUtils.mkdir_p(draft.dirname)
    draft.write("# My draft\n\nLocal thinking.\n")

    When "linking the draft to issue 1 and pushing"
    accessor.link("1", file: draft.to_s, org: false)
    accessor.push(nil, org: false)

    Then "the draft moved to the conventional name and its content is published; the link's frame fetched the issue " \
         "and said what it kept"
    !draft.exist?
    header, _body = read_plan(root, "gh-1-existing-issue.plan.md")
    header.issue_ref == "#{REPO}#1"
    issues.get(REPO, 1).body == "# My draft\n\nLocal thinking.\n"
    linked = root / ".cursor" / "plans" / "gh-1-existing-issue.plan.md"
    ui.rows.take(4) == [
      [:frame, "Linking #{draft} to #{REPO}#1", 0],
      [:spin, "Fetching #{REPO}#1", 1],
      [:note, "{{v}} linked #{linked} to #{REPO}#1 (https://github.com/#{REPO}/issues/1)", 1],
      [:note, "local content kept — run `dev plan push` to publish it.", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "link <n> --parent --blocked-by places the existing issue; link <file> --parent places the created one" do
    Given "a parent, an existing issue, and two drafts"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    issues.create(REPO, title: "Theme plan", body: "# Theme plan\n")
    issues.create(REPO, title: "Existing issue", body: "# Existing issue\n")
    plans = root / ".cursor" / "plans"
    FileUtils.mkdir_p(plans)
    (plans / "a.plan.md").write("# Draft A\n")
    (plans / "b.plan.md").write("# Draft B\n")

    When "attaching one draft to the existing issue under the parent, and canonizing the other under it too"
    accessor.link("2", file: (plans / "a.plan.md").to_s, org: false, parent: "1", blocked_by: ["https://github.com/#{REPO}/issues/1"])
    accessor.link((plans / "b.plan.md").to_s, file: nil, org: false, parent: "1", blocked_by: [])

    Then "the existing issue was placed by its own id, the new one by its; the edge reads the URL form; neither was labelled"
    issues.sub_issue_adds == [["#{REPO}#1", 1002], ["#{REPO}#1", 1003]]
    issues.blocked_by_adds == [["#{REPO}#2", "#{REPO}#1"]]
    issues.writes.none? { |write| write.first == :add_labels }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "link <ref> attaches a draft to an issue in another repo, the file named by that repo and a bare --parent read there (dev#1183)" do
    Given "an issue and a parent in another repo of the org, and a draft here"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    issues.create("d3mlabs/ai-flow", title: "Theme plan", body: "# Theme plan\n")
    issues.create("d3mlabs/ai-flow", title: "Loose issue", body: "# Loose issue\n")
    draft = root / ".cursor" / "plans" / "draft.plan.md"
    FileUtils.mkdir_p(draft.dirname)
    draft.write("# My draft\n\nLocal thinking.\n")

    When "attaching it by ref, under the parent by its bare number"
    accessor.link("ai-flow#2", file: draft.to_s, org: false, parent: "1", blocked_by: [])

    Then "the draft moved under the repo's prefix, linked to ai-flow#2, placed under ai-flow#1"
    !draft.exist?
    linked = root / ".cursor" / "plans" / "gh-ai-flow-2-loose-issue.plan.md"
    Dev::Plan::Content.parse(linked.read).header.issue_ref == "d3mlabs/ai-flow#2"
    issues.sub_issue_adds == [["d3mlabs/ai-flow#1", 1002]]
    ui.rows.take(2) == [
      [:frame, "Linking #{draft} to d3mlabs/ai-flow#2", 0],
      [:spin, "Fetching d3mlabs/ai-flow#2", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "link <ref> --repo is refused — the ref names its repo — and the draft stands" do
    Given "an issue in another repo and a draft"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    issues.create("d3mlabs/ai-flow", title: "Loose issue", body: "# Loose issue\n")
    draft = root / ".cursor" / "plans" / "draft.plan.md"
    FileUtils.mkdir_p(draft.dirname)
    draft.write("# My draft\n")

    When "attaching with --repo beside the ref"
    error = assert_raises(Dev::Plan::Accessor::UsageError) { accessor.link("ai-flow#1", file: draft.to_s, org: false, repo: "ai-flow") }

    Then
    error.message.include?("takes no --repo")
    draft.exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "link <ref> with no file and #{what} asks for the file in the verb's own words" do
    Given "an issue and #{what}"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    issues.create(REPO, title: "Loose issue", body: "# Loose issue\n")
    plans = root / ".cursor" / "plans"
    FileUtils.mkdir_p(plans)
    drafts.each { |name| (plans / name).write("# #{name}\n") }

    When "attaching without naming the file"
    error = assert_raises(Dev::Plan::Accessor::UsageError) { accessor.link("1", file: nil, org: false) }

    Then
    error.message == "specify the plan file: dev plan link <ref> <file>"

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    what                  | drafts
    "no unlinked draft"   | []
    "two unlinked drafts" | ["a.plan.md", "b.plan.md"]
  end

  test "link <file> --repo creates the issue in the named repo, as new --repo does" do
    Given "an unlinked draft"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    draft = root / ".cursor" / "plans" / "draft.plan.md"
    FileUtils.mkdir_p(draft.dirname)
    draft.write("# Fresh node\n\nContent.\n")

    When "canonizing it into another repo"
    accessor.link(draft.to_s, file: nil, org: false, repo: "ai-flow")

    Then "the issue is ai-flow's, unlabelled, and the file is prefixed with the repo"
    issues.get("d3mlabs/ai-flow", 1).title == "Fresh node"
    issues.writes.none? { |write| write.first == :add_labels }
    header, _body = read_plan(root, "gh-ai-flow-1-fresh-node.plan.md")
    header.issue_ref == "d3mlabs/ai-flow#1"
    ui.rows.first == [:frame, "Creating an issue from #{draft} at d3mlabs/ai-flow", 0]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "link <file> creates a new issue from the draft (canonize)" do
    Given "an unlinked draft"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    draft = root / ".cursor" / "plans" / "draft.plan.md"
    FileUtils.mkdir_p(draft.dirname)
    draft.write("# Fresh plan\n\nContent.\n")

    When "canonizing it"
    accessor.link(draft.to_s, file: nil, org: false)

    Then "the issue is created from the H1 title with the draft's body, unheld — no label written (plans#139, dev#1297); " \
         "one frame, the create spun, the result and the file noted"
    issues.get(REPO, 1).title == "Fresh plan"
    issues.get(REPO, 1).body == "# Fresh plan\n\nContent.\n"
    header, _body = read_plan(root, "gh-1-fresh-plan.plan.md")
    header.issue_ref == "#{REPO}#1"
    issues.labels(Dev::Plan::IssueRef.new(owner_repo: REPO, number: 1)) == []
    issues.writes.none? { |write| write.first == :add_labels }
    ui.rows == [
      [:frame, "Creating an issue from #{draft} at #{REPO}", 0],
      [:spin, "Creating the issue at #{REPO}", 1],
      [:note, "{{v}} created #{REPO}#1 from #{draft} (https://github.com/#{REPO}/issues/1)", 1],
      [:note, "plan file: #{root / ".cursor" / "plans" / "gh-1-fresh-plan.plan.md"}", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "link <file> ships only the markdown body when Cursor put a session comment above the frontmatter (dev#198)" do
    Given "an unlinked draft in the layout Cursor's plan tool writes: session comment, frontmatter, markdown"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    draft = root / ".cursor" / "plans" / "draft.plan.md"
    FileUtils.mkdir_p(draft.dirname)
    session_comment = "<!-- 0396ea46-2344-40be-8e3b-e14cb3d4ffa5 -->\n"
    frontmatter = "---\ntodos:\n  - id: \"a\"\n    content: \"do it\"\n    status: pending\nisProject: false\n---\n"
    draft.write("#{session_comment}#{frontmatter}# Fresh plan\n\nContent.\n")

    When "canonizing it"
    accessor.link(draft.to_s, file: nil, org: false)

    Then "the issue body is the markdown alone, and the local file keeps the comment and frontmatter under the header"
    issues.get(REPO, 1).body == "# Fresh plan\n\nContent.\n"
    linked = Dev::Plan::Content.parse((root / ".cursor" / "plans" / "gh-1-fresh-plan.plan.md").read)
    linked.header.issue_ref == "#{REPO}#1"
    linked.session_comment == session_comment
    linked.frontmatter == frontmatter
    linked.body == "# Fresh plan\n\nContent.\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "status reports clean, ahead, behind, and diverged plans" do
    Given "four linked plans in each sync state, in a repository whose gitignore git can be asked about"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    system("git", "init", "-q", root.to_s, exception: true)
    accessor.new_plan("Clean plan", blank: false, org: false)
    accessor.new_plan("Ahead plan", blank: false, org: false)
    accessor.new_plan("Behind plan", blank: false, org: false)
    accessor.new_plan("Diverged plan", blank: false, org: false)
    plans = root / ".cursor" / "plans"
    [["gh-2-ahead-plan.plan.md", 2], ["gh-4-diverged-plan.plan.md", 4]].each do |name, _n|
      path = plans / name
      header, body = Dev::Plan::Header.split(path.read)
      path.write(header.render + body + "\nlocal edit\n")
    end
    issues.edit_remotely(REPO, 3, body: "# Behind plan\n\nremote edit\n")
    issues.edit_remotely(REPO, 4, body: "# Diverged plan\n\nremote edit\n")
    ui.events.clear

    When "listing status"
    accessor.status

    Then "one frame for the plans dir: the footprint fact first, a fetch spun per issue, then one aligned line per plan"
    ui.rows.take(6) == [
      [:frame, "Linked plans (#{plans})", 0],
      [:note, "{{x}} .cursor/plans/ is not gitignored — run `dev learnings init --gitignore`.", 1],
      [:spin, "Fetching #{REPO}#1", 1],
      [:spin, "Fetching #{REPO}#2", 1],
      [:spin, "Fetching #{REPO}#3", 1],
      [:spin, "Fetching #{REPO}#4", 1],
    ]
    ui.rows.drop(6) == [
      [:note, "#{"clean".ljust(10)} #{"#{REPO}#1".ljust(30)} #{plans / "gh-1-clean-plan.plan.md"}", 1],
      [:note, "#{"ahead".ljust(10)} #{"#{REPO}#2".ljust(30)} #{plans / "gh-2-ahead-plan.plan.md"}", 1],
      [:note, "#{"behind".ljust(10)} #{"#{REPO}#3".ljust(30)} #{plans / "gh-3-behind-plan.plan.md"}", 1],
      [:note, "#{"diverged".ljust(10)} #{"#{REPO}#4".ljust(30)} #{plans / "gh-4-diverged-plan.plan.md"}", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "status is silent about the footprint when the plans dir is gitignored" do
    Given "a repo ignoring .cursor/plans/ and no linked plans"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, = build_env(dir, ui: ui)
    (root / ".gitignore").write(".cursor/plans/\n")

    When "listing status"
    accessor.status

    Then "the frame holds only the no-plans line"
    ui.rows == [
      [:frame, "Linked plans (#{root / ".cursor" / "plans"})", 0],
      [:note, "no linked plans in #{root / ".cursor" / "plans"}.", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "hook-after-edit auto-pushes an edited linked plan" do
    Given "a linked plan with fresh local edits, as the afterFileEdit hook sees it"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Carve system", blank: false, org: false)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    header, _body = Dev::Plan::Header.split(path.read)
    path.write(header.render + "# Carve system\n\nAgent edit.\n")
    payload = StringIO.new(JSON.generate(file_path: path.to_s))

    When "the hook fires"
    accessor.hook_after_edit(payload)

    Then "the edit is on the issue"
    issues.get(REPO, 1).body == "# Carve system\n\nAgent edit.\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "hook-after-edit no-ops for unlinked plans and non-plan files" do
    Given "an unlinked draft and a source file"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, _issues = build_env(dir)
    draft = root / ".cursor" / "plans" / "draft.plan.md"
    FileUtils.mkdir_p(draft.dirname)
    draft.write("# Draft\n")
    source = root / "main.rb"
    source.write("puts 1\n")

    When "the hook fires for each"
    accessor.hook_after_edit(StringIO.new(JSON.generate(file_path: draft.to_s)))
    accessor.hook_after_edit(StringIO.new(JSON.generate(file_path: source.to_s)))

    Then "nothing raises and nothing syncs (no issues exist to sync to)"
    draft.read == "# Draft\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push on an unlinked file raises UsageError" do
    Given "an unlinked draft"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, _issues = build_env(dir)
    draft = root / ".cursor" / "plans" / "draft.plan.md"
    FileUtils.mkdir_p(draft.dirname)
    draft.write("# Draft\n")

    When "pushing it explicitly"
    accessor.push(draft.to_s, org: false)

    Then
    raises Dev::Plan::Accessor::UsageError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "link and push ship markdown only — Cursor frontmatter stays local" do
    Given "a Cursor draft with YAML frontmatter"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    draft = root / ".cursor" / "plans" / "draft.plan.md"
    FileUtils.mkdir_p(draft.dirname)
    draft.write("#{CURSOR_FRONTMATTER}# Squeeze visual\n\nImprove the membrane.\n")

    When "canonizing and pushing"
    accessor.link(draft.to_s, file: nil, org: false)

    Then "the issue body is markdown-only and the local file keeps frontmatter"
    issues.get(REPO, 1).title == "Squeeze visual"
    issues.get(REPO, 1).body == "# Squeeze visual\n\nImprove the membrane.\n"
    !issues.get(REPO, 1).body.include?("isProject:")
    header, body, frontmatter = read_plan(root, "gh-1-squeeze-visual.plan.md")
    header.issue_ref == "#{REPO}#1"
    body == "# Squeeze visual\n\nImprove the membrane.\n"
    frontmatter == CURSOR_FRONTMATTER

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull preserves local Cursor frontmatter while replacing the markdown body" do
    Given "a linked plan with local frontmatter whose issue moved ahead"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    accessor.new_plan("Carve system", blank: false, org: false)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    plan = Dev::Plan::Content.parse(path.read)
    path.write(Dev::Plan::Content.new(
      header: plan.header, frontmatter: CURSOR_FRONTMATTER, body: plan.body,
    ).render)
    issues.edit_remotely(REPO, 1, body: "# Carve system\n\nRemote addition.\n")

    When "pulling"
    accessor.pull("1", merge: false, org: false)

    Then "the markdown matches the remote and frontmatter is untouched"
    _header, body, frontmatter = read_plan(root, "gh-1-carve-system.plan.md")
    body == "# Carve system\n\nRemote addition.\n"
    frontmatter == CURSOR_FRONTMATTER

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "frontmatter-only edits leave the plan clean and push is a no-op" do
    Given "a linked plan whose only local change is Cursor todos"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, issues = build_env(dir, ui: ui)
    accessor.new_plan("Carve system", blank: true, org: false)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    plan = Dev::Plan::Content.parse(path.read)
    path.write(Dev::Plan::Content.new(
      header: plan.header, frontmatter: CURSOR_FRONTMATTER, body: plan.body,
    ).render)

    When "checking status and pushing"
    accessor.status
    accessor.push(nil, org: false)

    Then "status is clean, the issue is unchanged, and frontmatter remains local"
    ui.out_text.match?(/^clean\s+#{REPO}#1/)
    issues.get(REPO, 1).body == "# Carve system\n"
    _header, body, frontmatter = read_plan(root, "gh-1-carve-system.plan.md")
    body == "# Carve system\n"
    frontmatter == CURSOR_FRONTMATTER

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pull --merge merges markdown only and keeps local frontmatter" do
    Given "a diverged plan with local Cursor frontmatter"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    base = "# Plan\n\nalpha\n\none\ntwo\nthree\nfour\n\nomega\n"
    issues.create(REPO, title: "Plan", body: "#{base}\n")
    accessor.pull("1", merge: false, org: false)
    path = root / ".cursor" / "plans" / "gh-1-plan.plan.md"
    plan = Dev::Plan::Content.parse(path.read)
    path.write(Dev::Plan::Content.new(
      header: plan.header,
      frontmatter: CURSOR_FRONTMATTER,
      body: base.sub("alpha", "alpha LOCAL"),
    ).render)
    issues.edit_remotely(REPO, 1, body: "#{base.sub("omega", "omega REMOTE")}\n")

    When "pulling with --merge"
    accessor.pull("1", merge: true, org: false)

    Then "both markdown edits land and frontmatter is preserved"
    _header, body, frontmatter = read_plan(root, "gh-1-plan.plan.md")
    body == base.sub("alpha", "alpha LOCAL").sub("omega", "omega REMOTE")
    frontmatter == CURSOR_FRONTMATTER

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "init scaffolds the plan workflow stub into the repo, and nothing under .github/ISSUE_TEMPLATE" do
    Given "a repo without a plan workflow"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, _issues = build_env(dir, ui: ui)

    When "running init"
    accessor.init

    Then "the stub is written verbatim from dev's shipped copy, no issue template appears; " \
         "one frame names the file, the result says commit"
    workflow = Dev::Plan::DispatchWorkflow.new(root: root)
    workflow.path.read == workflow.source.read
    !(root / ".github" / "ISSUE_TEMPLATE").exist?
    ui.rows == [
      [:frame, "Plan workflow stub (#{workflow.path})", 0],
      [:note, "{{v}} created #{workflow.path} — commit it so `dev plan build` can dispatch this repo's nodes.", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "init is a no-op when the stub is already up to date" do
    Given "a freshly scaffolded repo"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, _issues = build_env(dir, ui: ui)
    accessor.init
    ui.events.clear

    When "running init again"
    accessor.init

    Then
    ui.rows.select { |kind, _text, _depth| kind == :note } == [
      [:note, "{{v}} #{Dev::Plan::DispatchWorkflow.new(root: root).path} is up to date.", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "init updates a stale marker-carrying stub" do
    Given "a stub from an older dev"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, _issues = build_env(dir, ui: ui)
    workflow = Dev::Plan::DispatchWorkflow.new(root: root)
    FileUtils.mkdir_p(workflow.path.dirname)
    workflow.path.write(workflow.source.read.sub("@v0", "@v1"))

    When "running init"
    accessor.init

    Then "it is overwritten and the result points at git diff for review"
    workflow.path.read == workflow.source.read
    ui.rows.select { |kind, _text, _depth| kind == :note } == [
      [:note, "{{v}} updated #{workflow.path} — review with `git diff`, then commit.", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "init leaves a repo-owned workflow (no marker) untouched" do
    Given "a repo that owns its plan workflow"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, root, _issues = build_env(dir, ui: ui)
    workflow = Dev::Plan::DispatchWorkflow.new(root: root)
    FileUtils.mkdir_p(workflow.path.dirname)
    owned_workflow = "name: dev plan\non:\n  workflow_dispatch:\n"
    workflow.path.write(owned_workflow)

    When "running init"
    accessor.init

    Then "the file is untouched and reported as repo-owned — a fact, not a failure, so no glyph"
    workflow.path.read == owned_workflow
    ui.rows.select { |kind, _text, _depth| kind == :note } == [
      [:note, "#{workflow.path} is repo-owned (no dev marker) — left untouched.", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "push strips previously published frontmatter from the issue body" do
    Given "an issue that still carries Cursor frontmatter from the old sync bug"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, root, issues = build_env(dir)
    polluted = "#{CURSOR_FRONTMATTER}# Carve system\n"
    issue = issues.create(REPO, title: "Carve system", body: polluted)
    path = root / ".cursor" / "plans" / "gh-1-carve-system.plan.md"
    FileUtils.mkdir_p(path.dirname)
    header = Dev::Plan::Header.new(owner_repo: REPO, number: 1, synced_at: issue.updated_at)
    path.write(Dev::Plan::Content.new(
      header: header, frontmatter: CURSOR_FRONTMATTER, body: "# Carve system\n",
    ).render)
    merge_base = Dev::Plan::MergeBase.new(state_dir: File.join(dir, "state"))
    merge_base.write(REPO, 1, polluted, synced_at: issue.updated_at)

    When "pushing the linked plan"
    accessor.push(path.to_s, org: false)

    Then "the issue is cleaned to markdown-only"
    issues.get(REPO, 1).body == "# Carve system\n"
    !issues.get(REPO, 1).body.include?("---\n")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "refresh_host converges the shipped skills and the org learnings for the workspace" do
    Given "an accessor over a recording host service"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    host = RecordingHostService.new
    root = Pathname.new(dir)
    ui = RecordingUi.new
    accessor = Dev::Plan::Accessor.new(project_root: root, ui: ui, issues: FakePlanIssues.new,
      settings: FakePlanSettings.new, host_service: host)

    When "refreshing"
    accessor.refresh_host

    Then "skills first, then learnings scoped to the workspace root — silently: hygiene riding a verb says nothing"
    host.calls == [[:sync_skills, root], [:sync_learnings, root]]
    ui.rows == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The issue's shape for `graph`: plans#106 splits into 95, 104 and 105;
  # ai-flow#253 (under 95) waits on its sibling ai-flow#231 and on
  # ai-flow#252, a node of 105. dev#1 is this repo's own leaf. The build
  # user is plans#106's assignee, so every node under it inherits the
  # driver its row names (dev#1295); dev#1 has none.
  def graph_store
    FakePlanStore.new
      .add("plans#106", title: "Plan the driver", assignees: [BUILD_USER])
      .add("plans#95", title: "Carve ai-flow", parent: "plans#106")
      .add("plans#104", title: "The model", parent: "plans#106")
      .add("plans#105", title: "The executor", parent: "plans#106", blocked_by: ["plans#104"])
      .add("ai-flow#231", title: "Build node", parent: "plans#95")
      .add("ai-flow#253", title: "Drive", parent: "plans#95", blocked_by: ["ai-flow#231", "ai-flow#252"])
      .add("ai-flow#252", title: "Executor port", parent: "plans#105")
      .add("#{REPO}#1", title: "This repo's leaf", blocked_by: ["other/private#9"])
  end

  # The accessor over an in-memory store for `graph`; the local run
  # records it derives over live under `dir`, never the machine's state home.
  def build_graph_env(dir, ui: RecordingUi.new, store: graph_store)
    project = Dir.mktmpdir("repo-", dir)
    FileUtils.mkdir_p(File.join(project, ".git"))
    Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: Pathname.new(project), ui: ui, issues: FakePlanIssues.new, settings: FakePlanSettings.new,
      host_service: NoopHostService.new, store: store, build_records: build_records(dir),
    )
  end

  # Another driver's record under `dir` — of `driver_ref`, its driver `pid` —
  # holding one run record per `runs` entry: `[ref text, outcome]`, an
  # outcome of nil for a pass still in flight. A completed pass exited
  # with 1 unless `exited: false`: then it was killed, and its record has
  # no exit status (dev#1240 — the one failure a record still derives
  # on a node without the label).
  def other_build(dir, id:, driver_ref:, pid: Process.pid, started_at: Time.utc(2026, 12, 23, 9), runs: [], exited: true)
    facts = Dev::Plan::BuildRecord::Driver.new(
      ref: driver_ref, pid: pid, command: "dev plan build #{driver_ref} --local", started_at: started_at, checkout: Pathname("/src/demo"),
    )
    record = build_records(dir).create(id: id, driver: facts)
    runs.each_with_index do |(text, outcome), index|
      node = Dev::Plan::IssueRef.parse(text, default_repo: REPO)
      record.write_run(
        Dev::Plan::BuildRecord::RunRecord.new(
          ref: node, dispatch_id: "20261223T09010#{index}Z-ab#{index}#{index}",
          status: outcome ? Dev::Plan::Run::Status::Completed : Dev::Plan::Run::Status::InProgress, outcome: outcome,
          exit_status: outcome && exited ? 1 : nil, pid: 4242, dispatched_at: Time.utc(2026, 12, 23, 9, 1, index), ended_at: outcome && Time.utc(2026, 12, 23, 9, 2),
          worktree: outcome == Dev::Plan::Run::Outcome::Failure ? Pathname("/src/#{node.owner_repo}/.git/dev/worktrees/#{node.number}") : nil,
          log: record.log_path(node.number),
        ),
      )
    end
    record
  end

  test "graph derives over this machine's local run records: a sub-plan's node whose pass failed in that sub-plan's driver reads ❌ on the parent's graph, by id in the snapshot (dev#1179)" do
    Given "plans#95's driver, finished, left ai-flow#253's pass killed — failed with no exit status, no label written; plans#105's left ai-flow#252 in flight under a live driver"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    out = StringIO.new
    other_build(
      dir, id: "20261223T090000Z-0001", driver_ref: Dev::Plan::IssueRef.parse("plans#95", default_repo: REPO),
      runs: [["ai-flow#253", Dev::Plan::Run::Outcome::Failure]], exited: false,
    )
    other_build(dir, id: "20261223T091000Z-0002", driver_ref: Dev::Plan::IssueRef.parse("plans#105", default_repo: REPO), runs: [["ai-flow#252", nil]])

    When
    build_graph_env(dir, ui: ui).graph("plans#106", deep: true)
    build_graph_env(dir).graph("plans#106", deep: true, json: true, out: out)

    Then "the sub-plans read what their nodes do — failed, running — and the leaf rows carry the run each record names, the inherited driver in the column"
    ui.rows.select { |(kind, _, _)| kind == :note } == [
      [:note, "🟢 ready       #{BUILD_USER}  ai-flow#231  Build node", 1],
      [:note, "❌ failed      #{BUILD_USER}  plans#95     Carve ai-flow — sub-plan of 2", 1],
      [:note, "⏳ running     #{BUILD_USER}  ai-flow#252  Executor port — local:20261223T090100Z-ab00", 1],
      [:note, "🟢 ready       #{BUILD_USER}  plans#104    The model", 1],
      [:note, "❌ failed      #{BUILD_USER}  ai-flow#253  Drive — local:20261223T090100Z-ab00", 1],
      [:note, "⛔ blocked     #{BUILD_USER}  plans#105    The executor — sub-plan of 1", 1],
      [:note, "                                               ↳ blocked by plans#104 (ready)", 1],
      [:note, "ready: ai-flow#231, plans#104", 1],
    ]
    JSON.parse(out.string)["nodes"].to_h { |node| [node["ref"], [node["state"], node["run"]]] }.slice("d3mlabs/ai-flow#253", "d3mlabs/ai-flow#252") == {
      "d3mlabs/ai-flow#253" => ["failed", "local:20261223T090100Z-ab00"],
      "d3mlabs/ai-flow#252" => ["running", "local:20261223T090100Z-ab00"],
    }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph shows a leaf whose local pass succeeded with no mark read yet as ⌛ unmarked, the unseen mark on its row (dev#1291)" do
    Given "plans#95's driver ran ai-flow#231 to success; the store shows no PR on it yet"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    out = StringIO.new
    other_build(
      dir, id: "20261223T090000Z-0001", driver_ref: Dev::Plan::IssueRef.parse("plans#95", default_repo: REPO),
      runs: [["ai-flow#231", Dev::Plan::Run::Outcome::Success]],
    )

    When
    build_graph_env(dir, ui: ui).graph("plans#95")
    build_graph_env(dir).graph("plans#95", json: true, out: out)

    Then
    ui.rows.select { |(kind, _, _)| kind == :note }.first(2) == [
      [:note, "⌛ unmarked    #{BUILD_USER}  ai-flow#231  Build node — local:20261223T090100Z-ab00", 1],
      [:note, "                                               ↳ its pass succeeded — the PR or completed closure it left is not yet read", 1],
    ]
    JSON.parse(out.string)["nodes"].find { |node| node["ref"] == "d3mlabs/ai-flow#231" }.slice("state", "glyph", "reason") == {
      "state" => "unmarked", "glyph" => "⌛", "reason" => "its pass succeeded — the PR or completed closure it left is not yet read"
    }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph drops a run record left in flight by a driver that is gone: the node reads ready again, and the frame says which build dir left it; --json says nothing" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    out = StringIO.new
    dead_pid = spawn("true").tap { |pid| Process.wait(pid) }
    dead = other_build(
      dir, id: "20261223T090000Z-0001", driver_ref: Dev::Plan::IssueRef.parse("plans#95", default_repo: REPO), pid: dead_pid,
      runs: [["ai-flow#231", nil]],
    )

    When
    build_graph_env(dir, ui: ui).graph("plans#95")
    build_graph_env(dir).graph("plans#95", json: true, out: out)

    Then
    ui.rows == [
      [:frame, "Graph of d3mlabs/plans#95 (the subtree)", 0],
      [:spin, "Reading d3mlabs/plans#95's reach off GitHub", 1],
      [
        :note,
        "{{!}} ai-flow#231: its pass under #{dead.dir} was abandoned — the driver of build 20261223T090000Z-0001 (pid #{dead_pid}) " \
          "is gone before it ended; no run read from it",
        1,
      ],
      [:note, "🟢 ready       #{BUILD_USER}  ai-flow#231  Build node", 1],
      [:note, "⛔ blocked     #{BUILD_USER}  ai-flow#253  Drive", 1],
      [:note, "                                               ↳ blocked by ai-flow#231 (ready), ai-flow#252 (ready)", 1],
      [:note, "ready: ai-flow#231", 1],
    ]
    JSON.parse(out.string)["nodes"].find { |node| node["ref"] == "d3mlabs/ai-flow#231" }.values_at("state", "run") == ["ready", nil]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph <plan> lists the sub-plans as nodes with derived states, in one frame, the spin naming the read" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor = build_graph_env(dir, ui: ui)

    When
    accessor.graph("plans#106")

    Then
    ui.rows == [
      [:frame, "Graph of d3mlabs/plans#106 (the subtree)", 0],
      [:spin, "Reading d3mlabs/plans#106's reach off GitHub", 1],
      [:note, "🟢 ready       #{BUILD_USER}  plans#95   Carve ai-flow — sub-plan of 2", 1],
      [:note, "🟢 ready       #{BUILD_USER}  plans#104  The model", 1],
      [:note, "⛔ blocked     #{BUILD_USER}  plans#105  The executor — sub-plan of 1", 1],
      [:note, "                                             ↳ blocked by plans#104 (ready)", 1],
      [:note, "ready: plans#95, plans#104", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph <leaf> --reach shows its upstream across plans, externals labelled with their plan; bare shows the leaf alone, waiting (dev#1163)" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    reach_ui = RecordingUi.new
    subtree_ui = RecordingUi.new

    When
    build_graph_env(dir, ui: reach_ui).graph("ai-flow#253", reach: true)
    build_graph_env(dir, ui: subtree_ui).graph("ai-flow#253")

    Then "the driver is read as far as the reach loaded — a leaf's reach loads its plan, not the plan above it where the assignee is, as the hold is read (dev#1295): the column reads — for each"
    reach_ui.rows.fetch(0) == [:frame, "Graph of d3mlabs/ai-flow#253 (the reach)", 0]
    reach_ui.rows.select { |(kind, _, _)| kind == :note } == [
      [:note, "🟢 ready       —  ai-flow#231  Build node (plans#95)", 1],
      [:note, "🟢 ready       —  ai-flow#252  Executor port (plans#105)", 1],
      [:note, "⛔ blocked     —  ai-flow#253  Drive", 1],
      [:note, "                               ↳ blocked by ai-flow#231 (ready), ai-flow#252 (ready)", 1],
      [:note, "ready: ai-flow#231, ai-flow#252", 1],
    ]
    subtree_ui.rows == [
      [:frame, "Graph of d3mlabs/ai-flow#253 (the subtree)", 0],
      [:spin, "Reading d3mlabs/ai-flow#253's reach off GitHub", 1],
      [:note, "⛔ blocked     —  ai-flow#253  Drive", 1],
      [:note, "                               ↳ blocked by ai-flow#231 (ready), ai-flow#252 (ready)", 1],
      [:note, "ready: nothing", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph repo#n from a checkout under another owner reads the repo under the default_org setting, not the origin's owner" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    out = StringIO.new
    project = Dir.mktmpdir("fork-", dir)
    FileUtils.mkdir_p(File.join(project, ".git"))
    accessor = Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: "JPDuchesne/demo"),
      project_root: Pathname.new(project), ui: ui, issues: FakePlanIssues.new, settings: FakePlanSettings.new,
      host_service: NoopHostService.new, store: graph_store, build_records: build_records(dir),
    )

    When
    accessor.graph("plans#95", json: true, out: out)

    Then
    JSON.parse(out.string)["plan"] == "d3mlabs/plans#95"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph --json prints the snapshot alone on out and says nothing through the Ui but the spin" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    out = StringIO.new

    When
    build_graph_env(dir, ui: ui).graph("95", json: true, deep: true, out: out)

    Then "a bare number is this repo's — and 95 is not an issue here; json never speaks through the Ui"
    ui.rows == []
    out.string.empty?
    raises Dev::Plan::Store::UnreadableError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph --json for a readable ref: the snapshot alone on out, the Ui silent — the subtree bare, the external row under --reach" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    out = StringIO.new

    When
    build_graph_env(dir, ui: ui).graph("plans#95", reach: reach, json: true, out: out)

    Then
    data = JSON.parse(out.string)
    data["schema"] == Dev::Plan::Snapshot::SCHEMA
    data["plan"] == "d3mlabs/plans#95"
    data["nodes"].map { |node| [node["ref"], node["external"], node["plan"]] } == [
      ["d3mlabs/ai-flow#231", false, "d3mlabs/plans#95"],
      (["d3mlabs/ai-flow#252", true, "d3mlabs/plans#105"] if reach),
      ["d3mlabs/ai-flow#253", false, "d3mlabs/plans#95"],
    ].compact
    ui.rows == []

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    reach | _
    false | nil
    true  | nil
  end

  test "graph names each node's driver: the column reads the inherited assignee or `—`, --json carries it as `driver` (dev#1295) beside `requester` (dev#1298)" do
    Given "plans#106's subtree under the build user beside its owner, one leaf handed to another human, and this repo's leaf nobody is assigned to"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    plan_out = StringIO.new
    leaf_out = StringIO.new
    store = graph_store
      .add("plans#106", title: "Plan the driver", assignees: [BUILD_USER, "JPDuchesne"])
      .add("ai-flow#231", title: "Build node", parent: "plans#95", assignees: [BUILD_USER, "pat"])
      .add("#{REPO}#1", title: "This repo's leaf")

    When
    build_graph_env(dir, ui: ui, store: store).graph("1")
    build_graph_env(dir, store: store).graph("plans#106", deep: true, json: true, out: plan_out)
    build_graph_env(dir, store: store).graph("1", json: true, out: leaf_out)

    Then "the leaf's row reads — in the driver column; the JSON names the root's driver on every node under it, and none on the leaf; " \
      "the requester rides beside the driver: the leaf's own human, else the plan's, and nobody on a leaf with neither"
    ui.rows.include?([:note, "🟢 ready       #{Dev::Plan::DriverIdentity::NONE_CELL}  demo#1  This repo's leaf", 1])
    JSON.parse(plan_out.string)["nodes"].to_h { |node| [node["ref"], node["driver"]] } == {
      "d3mlabs/ai-flow#231" => BUILD_USER, "d3mlabs/plans#95" => BUILD_USER, "d3mlabs/ai-flow#252" => BUILD_USER,
      "d3mlabs/plans#104" => BUILD_USER, "d3mlabs/ai-flow#253" => BUILD_USER, "d3mlabs/plans#105" => BUILD_USER,
    }
    JSON.parse(leaf_out.string)["nodes"].map { |node| node.values_at("ref", "driver") } == [["#{REPO}#1", nil]]
    JSON.parse(plan_out.string)["nodes"].to_h { |node| [node["ref"], node["requester"]] } == {
      "d3mlabs/ai-flow#231" => ["pat"], "d3mlabs/plans#95" => ["JPDuchesne"], "d3mlabs/ai-flow#252" => ["JPDuchesne"],
      "d3mlabs/plans#104" => ["JPDuchesne"], "d3mlabs/ai-flow#253" => ["JPDuchesne"], "d3mlabs/plans#105" => ["JPDuchesne"],
    }
    JSON.parse(leaf_out.string)["nodes"].map { |node| node.values_at("ref", "requester") } == [["#{REPO}#1", nil]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # dev#1300 named the driver on each row in the footer's words; dev#1383
  # (plans#139, *the driver is a column, not a state*) moves it into a
  # column — the login alone — while the board's footer keeps its caption.
  test "graph over a plan another identity drives shows the owner's login in the driver column of every row; the board's footer keeps the caption" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    alice = Dev::Plan::DriverIdentity.new(login: "alice")

    When
    build_graph_env(dir, ui: ui, store: linear_plan_store(driver: "alice")).graph("1")

    Then
    Dev::Plan::DriverIdentity.cell(alice) == "alice"
    ui.rows.include?([:note, "🟢 ready       alice  demo#10  Base", 1])
    ui.rows.include?([:note, "⛔ blocked     alice  demo#11  Dependent", 1])
    alice.caption == "driver alice"
    Dev::Plan::FrameComposer::UNOWNED == "#{Dev::Plan::DriverIdentity::NO_DRIVER} — b claims and drives"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph --check reports each finding, then fails the verb on any failure with the typed error; exit is the Runner's" do
    Given "this repo's leaf, blocked by an issue the caller cannot read"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new

    When
    build_graph_env(dir, ui: ui).graph("1", check: true)

    Then
    ui.rows.include?([:note, "{{x}} failure: other/private#9 cannot be read: other/private#9 cannot be read", 1])
    ui.rows.include?([:note, "{{i}} notice: demo#1 is opaque (no `### Scope` subsections) — no contract to check", 1])
    error = raises Dev::Plan::Accessor::ChecksFailedError
    error.message == "d3mlabs/demo#1: 1 check failure — the plan does not build until fixed"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph --check counts its failures in the error" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    store = graph_store.add("#{REPO}#1", title: "Leaf", blocked_by: ["other/private#9", "other/private#8"])

    When
    build_graph_env(dir, store: store).graph("1", check: true)

    Then
    error = raises Dev::Plan::Accessor::ChecksFailedError
    error.message == "d3mlabs/demo#1: 2 check failures — the plan does not build until fixed"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph --check on a plan with notices alone passes" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new

    When
    build_graph_env(dir, ui: ui).graph("plans#106", check: true)

    Then
    ui.rows.count { |(_, text, _)| text.start_with?("{{i}} notice: ") } == 4
    ui.rows.none? { |(_, text, _)| text.start_with?("{{x}}") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph --org roots at every open plan of the org plans repo; --deep opens each" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    out = StringIO.new

    When
    build_graph_env(dir, ui: ui).graph(nil, org: true)
    build_graph_env(dir).graph(nil, org: true, deep: true, json: true, out: out)

    Then
    ui.rows == [
      [:frame, "Graph of d3mlabs/plans's open plans", 0],
      [:spin, "Reading d3mlabs/plans's open plans off GitHub", 1],
      [:note, "🟢 ready       #{BUILD_USER}  plans#106  Plan the driver — sub-plan of 3", 1],
      [:note, "ready: plans#106", 1],
    ]
    JSON.parse(out.string)["nodes"].map { |node| node["ref"] }.sort ==
      %w[d3mlabs/ai-flow#231 d3mlabs/ai-flow#252 d3mlabs/ai-flow#253 d3mlabs/plans#104 d3mlabs/plans#105 d3mlabs/plans#106 d3mlabs/plans#95]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "graph refuses #{args.inspect} with the usage error: #{reason}" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor = build_graph_env(dir)

    When
    accessor.graph(*args, org: org)

    Then
    raises Dev::Plan::Accessor::UsageError

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    args          | org   | reason
    [nil]         | false | "a ref is required without --org"
    ["plans#1"]   | true  | "--org takes no ref"
    ["not-a-ref"] | false | "the ref must be one of the forms"
  end

  # The accessor over a recording pass; the fake issues API answers the
  # viewer as `operator` unless `viewer_login` says otherwise (a block
  # standing for what `gh api user` returns under this token).
  def build_node_env(dir, ui: RecordingUi.new, settings: FakePlanSettings.new, viewer_login: -> { "operator" })
    project = Dir.mktmpdir("repo-", dir)
    FileUtils.mkdir_p(File.join(project, ".git"))
    node_pass = RecordingNodePass.new
    issues = FakePlanIssues.new
    issues.define_singleton_method(:viewer_login) { viewer_login.call }
    accessor = Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: Pathname.new(project), ui: ui, issues: issues, settings: settings,
      host_service: NoopHostService.new, node_pass: node_pass,
    )
    [accessor, node_pass]
  end

  def dispatch_env
    {
      "GITHUB_ACTIONS" => "true", "GITHUB_SERVER_URL" => "https://github.com", "GITHUB_REPOSITORY" => REPO,
      "GITHUB_RUN_ID" => "777", "GITHUB_JOB" => "build-node", "GITHUB_STEP_SUMMARY" => "/tmp/summary.md",
      "DEV_PLAN_BASES" => "ai/11-first", "DEV_PLAN_REQUESTER" => "JPDuchesne", "DEV_PLAN_DISPATCH_DRIVER" => "d3mlabs-buildhost",
      "DEV_PLAN_DISPATCH_ID" => "20261219T091502Z-7f3a", "DEV_PLAN_MODEL" => "acme-mini", "DEV_PLAN_DRIVER_RUN" => "",
    }
  end

  # What `gh api user` says under an App installation token: a captured sample of the port's refusal, not a string dev wrote.
  APP_TOKEN_REFUSAL = "gh api user failed: gh: Resource not accessible by integration (HTTP 403)"
  # The token's login read as an App installation's would be: the port's typed refusal.
  APP_TOKEN_LOGIN = -> { raise Dev::Plan::Issues::Error, APP_TOKEN_REFUSAL }

  test "build-node in a job reads the dispatch from the environment — the identity the driver drove as among it — the refs against this repo, and frames the pass" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, node_pass = build_node_env(dir, ui: ui)

    When
    accessor.build_node("10", "plans#12", environment: dispatch_env)

    Then
    job = node_pass.jobs.fetch(0)
    job.plan == Dev::Plan::IssueRef.new(owner_repo: REPO, number: 10)
    job.node == Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 12)
    job.requester == Dev::Plan::Requester.new(logins: ["JPDuchesne"])
    job.driver == Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost")
    job.bases == ["ai/11-first"]
    job.model == "acme-mini"
    job.run_url == "https://github.com/#{REPO}/actions/runs/777"
    !job.local?
    ui.rows.fetch(0) == [:frame, "Building d3mlabs/plans#12 of d3mlabs/demo#10", 0]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build-node --local mints the job for the token's viewer, who drives as the token too under no `plan.driver` — one read of GitHub for both — with --model over the environment's and the node as typed as the driver's ref" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    reads = 0
    ui = RecordingUi.new
    accessor, node_pass = build_node_env(dir, ui: ui, viewer_login: lambda {
      reads += 1
      "operator"
    })

    When
    accessor.build_node("10", "demo#12", model: "acme-large-v2", local: true, environment: dispatch_env)

    Then
    job = node_pass.jobs.fetch(0)
    job.local?
    job.requester == Dev::Plan::Requester.new(logins: ["operator"])
    job.driver == Dev::Plan::DriverIdentity.new(login: "operator")
    reads == 1
    ui.rows.fetch(0) == [:frame, "Building d3mlabs/demo#12 of d3mlabs/demo#10", 0]
    ui.rows.include?([:spin, "Reading who you are on GitHub", 1])
    job.model == "acme-large-v2"
    job.bases.nil?
    job.run_url.nil?
    job.driver_ref == "demo#12"
    job.driver_command == "dev plan build demo#12 --local --model acme-large-v2"
    !job.rework

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build-node --local drives as `plan.driver` when the machine declares one, the token's login still the requester" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, node_pass = build_node_env(dir, settings: FakePlanSettings.new(plan_driver: "d3mlabs-buildhost"))

    When
    accessor.build_node("10", "demo#12", local: true, environment: {})

    Then
    node_pass.jobs.fetch(0).requester == Dev::Plan::Requester.new(logins: ["operator"])
    node_pass.jobs.fetch(0).driver == Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build-node --local under #{label} with `plan.driver` unset is refused as not assignable, naming the setting, and no pass runs" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, node_pass = build_node_env(dir, viewer_login: viewer_login)

    When
    error = assert_raises(Dev::Plan::DriverIdentity::NotAssignableError) { accessor.build_node("10", "demo#12", local: true, environment: {}) }

    Then
    error.message.include?("plan.driver")
    node_pass.jobs.empty?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                        | viewer_login
    "an App installation token"  | APP_TOKEN_LOGIN
    "a bot's token"              | -> { "github-actions[bot]" }
  end

  # dev#1333: `--rework` rides on the job and names the frame; whether the
  # job may rework is the pass's preflight, so the accessor hands it
  # through for a dispatched job too.
  test "build-node --rework marks the job a rework — #{label} — and frames the pass as Reworking" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, node_pass = build_node_env(dir, ui: ui)

    When
    accessor.build_node("10", "demo#12", local: local, rework: true, environment: dispatch_env)

    Then
    job = node_pass.jobs.fetch(0)
    job.rework
    job.local? == local
    ui.rows.fetch(0) == [:frame, "Reworking d3mlabs/demo#12 of d3mlabs/demo#10", 0]

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label          | local
    "--local"      | true
    "under a job"  | false
  end

  test "build-node refuses #{args.inspect} outside a job: #{reason}" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, node_pass = build_node_env(dir)

    When
    accessor.build_node(*args, environment: {})

    Then
    raises error
    node_pass.jobs.empty?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    args                  | error                                        | reason
    ["not-a-ref", "12"]   | Dev::Plan::Accessor::UsageError              | "the plan must be a ref"
    ["10", "nope"]        | Dev::Plan::Accessor::UsageError              | "the node must be a ref"
    ["10", "12"]          | Dev::Plan::NodeJob::IncompleteDispatchError  | "no dispatch and no --local"
  end

  # The accessor over an in-memory store and a fake executor: `build`
  # reads the graph off the store, runs nodes through the executor and
  # speaks through the given Ui. Returns [accessor, issues, executor,
  # plans_dir] — the last the checkout's `.cursor/plans/`, where a
  # driver leaves the plan's files (plans#137).
  # The records every local driver writes live under `dir`, never the
  # machine's state home, and so do the merge bases the driver's plan
  # files record (plans#137); `screen` is the terminal a board would draw on
  # — none by default, as off a terminal; `dev_yml` is the checkout's
  # dev.yml, none by default, as a checkout without one — what the
  # driver reads nothing of (dev#1250), so a test writes one to show it;
  # `clock` is what the driver's plan files record as `read_at`.
  def build_plan_env(dir, store, ui: RecordingUi.new, settings: FakePlanSettings.new, executor: FakePlanExecutor.new, screen: nil,
    dev_yml: nil, clock: -> { READ_AT }, sleeper: Dev::Plan::Accessor::DEFAULT_SLEEPER)
    project = Dir.mktmpdir("repo-", dir)
    FileUtils.mkdir_p(File.join(project, ".git"))
    File.write(File.join(project, "dev.yml"), dev_yml) if dev_yml
    issues = FakePlanIssues.new
    issues.define_singleton_method(:viewer_login) { "operator" }
    accessor = Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: Pathname.new(project), ui: ui, issues: issues, settings: settings,
      merge_base: Dev::Plan::MergeBase.new(state_dir: File.join(dir, "state")),
      host_service: NoopHostService.new, store: store, executor_factory: ->(_local, _jobs, _err, _ui, _record) { executor },
      build_records: build_records(dir), node_locks: node_locks(dir), tick_locks: tick_locks(dir), repository_locks: repository_locks(dir), screen_factory: -> { screen },
      clock: clock, sleeper: sleeper,
    )
    [accessor, issues, executor, Dev::Plan::Workspace.new(project_root: Pathname.new(project)).plans_dir]
  end

  # The plan files a driver left under a checkout's `.cursor/plans/` (plans#137), by name.
  def plan_files(plans_dir)
    plans_dir.directory? ? plans_dir.glob(Dev::Plan::Workspace::PLAN_GLOB).sort : []
  end

  # A plan file's header and body, read back as the pulled file it is.
  def plan_content(path)
    Dev::Plan::Content.parse(File.read(path))
  end

  def build_records(dir)
    Dev::Plan::BuildRecords.new(root: Pathname(dir) / "plan-builds")
  end

  # The per-node locks under `dir`, never the machine's state home.
  def node_locks(dir)
    Dev::Plan::IssueLocks.new(dir: Pathname(dir) / "locks")
  end

  # The per-plan tick locks under `dir`, beside the node locks (plans#139).
  def tick_locks(dir)
    Dev::Plan::IssueLocks.new(dir: Pathname(dir) / "ticks")
  end

  # The per-checkout repository locks under `dir`, beside both (dev#1368).
  def repository_locks(dir)
    Dev::Plan::LockDir.new(dir: Pathname(dir) / "repos")
  end

  # The environment of a driver the plan workflow dispatched: GitHub's
  # variables and the requester the stub set.
  def driver_job_env
    {
      "GITHUB_ACTIONS" => "true", "GITHUB_REPOSITORY" => REPO, "GITHUB_RUN_ID" => "777", "GITHUB_JOB" => "plan",
      "DEV_PLAN_REQUESTER" => "JPDuchesne",
    }
  end

  def demo_ref(number)
    Dev::Plan::IssueRef.new(owner_repo: REPO, number: number)
  end

  # A plan in this repo: #10, then #11 on it. Its root is assigned to
  # `driver` — the token's login by default — so the relay driving as it
  # starts its leaves (plans#139, dev#1295).
  def linear_plan_store(plan_labels: [], driver: OPERATOR)
    FakePlanStore.new
      .add("#{REPO}#1", title: "Plan", labels: plan_labels, assignees: [driver])
      .add("#{REPO}#10", title: "Base", parent: "#{REPO}#1")
      .add("#{REPO}#11", title: "Dependent", parent: "#{REPO}#1", blocked_by: ["#{REPO}#10"])
  end

  # The linear plan with its base held: a first pass that starts nothing
  # with nothing in flight — a lull (dev#1232).
  def held_base_plan_store
    FakePlanStore.new
      .add("#{REPO}#1", title: "Plan", assignees: [OPERATOR])
      .add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", labels: ["held"])
      .add("#{REPO}#11", title: "Dependent", parent: "#{REPO}#1", blocked_by: ["#{REPO}#10"])
  end

  # A plan whose node waits on a node of another plan in this repo, both
  # the operator's.
  def two_plan_store
    FakePlanStore.new
      .add("#{REPO}#1", title: "Plan", assignees: [OPERATOR])
      .add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", blocked_by: ["#{REPO}#20"])
      .add("#{REPO}#2", title: "Other plan", assignees: [OPERATOR])
      .add("#{REPO}#20", title: "Prereq", parent: "#{REPO}#2")
  end

  def notes(ui)
    ui.rows.select { |kind, _text, _depth| kind == :note }.map { |_kind, text, _depth| text }
  end

  test "the dispatched driver drives the plan to its tally: dispatches each node to the pool as it becomes ready, frames it all" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = linear_plan_store
    accessor, _issues, executor = build_plan_env(dir, store, ui: ui)
    pull_request = PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/30", head: "ai/10-base")
    executor
      .finish(demo_ref(10)) { store.add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", pull_request: pull_request) }
      .finish(demo_ref(11)) do
        store.add("#{REPO}#11", title: "Dependent", parent: "#{REPO}#1", blocked_by: ["#{REPO}#10"], pull_request: pull_request)
      end

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", dispatched: true, watch: true, environment: {})

    Then "both nodes ran on the agent pool, the second on the first's head, each carrying the token's login as driver and — the plan naming no other human — as requester (dev#1298); the frame holds each pass's rows and the tally"
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.bases, dispatch.requester.logins, dispatch.driver.login, dispatch.runner, dispatch.driver_run] } ==
      [[demo_ref(10), [], ["operator"], "operator", "ai-build", nil], [demo_ref(11), ["ai/10-base"], ["operator"], "operator", "ai-build", nil]]
    ui.rows.fetch(1) == [:frame, "Building #{REPO}#1 (the subtree)", 0]
    ui.rows.none? { |_kind, text, _depth| text.include?("beyond its subtree") }
    notes(ui).none? { |text| text.include?("implies --watch") }
    notes(ui).include?("🟢 ready       demo#10  Base")
    notes(ui).include?("⛔ blocked     demo#11  Dependent")
    notes(ui).include?("                        ↳ blocked by demo#10 (ready)")
    notes(ui).include?("{{v}} dispatched demo#11 of demo#1 on ai/10-base — #{executor.dispatches.fetch(1).id}")
    notes(ui).last == "tally — built: demo#10, demo#11"
    # The token's login is read once — it is the identity — before the record is written (dev#1338), so before the frame opens.
    ui.rows.fetch(0) == [:spin, "Reading who you are on GitHub", 0]
    ui.rows.count { |_kind, text, _depth| text == "Reading who you are on GitHub" } == 1
    ui.rows.include?([:spin, "Reading #{REPO}#1's reach off GitHub", 1])
    ui.rows.none? { |_kind, text, _depth| text.include?("a driver of") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a laptop driver drives as `plan.driver` when the machine declares one: every dispatch carries it, and the requester is the plan's human beside it, never the token's login (dev#1298)" do
    Given "the plan handed to the build user beside its owner"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    store = linear_plan_store(driver: BUILD_USER).add("#{REPO}#1", title: "Plan", assignees: [BUILD_USER, "pat"])
    accessor, _issues, executor = build_plan_env(dir, store, settings: FakePlanSettings.new(plan_driver: BUILD_USER))
    executor
      .finish(demo_ref(10)) { store.add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", closure: Dev::Plan::Closure::Completed) }
      .finish(demo_ref(11)) { store.add("#{REPO}#11", title: "Dependent", parent: "#{REPO}#1", blocked_by: ["#{REPO}#10"], closure: Dev::Plan::Closure::Completed) }

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", dispatched: true, watch: true, environment: {})

    Then
    executor.dispatches.map { |dispatch| [dispatch.requester, dispatch.driver] } ==
      [[Dev::Plan::Requester.new(logins: ["pat"]), Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost")]] * 2

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a laptop driver under #{label} with `plan.driver` unset is refused as not assignable before anything is lifted or dispatched" do
    Given "a held plan"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    store = linear_plan_store
    accessor, issues, executor = build_plan_env(dir, store)
    issues.define_singleton_method(:viewer_login) { viewer_login.call }
    issues.seed_label(demo_ref(1), "held")

    When
    error = assert_raises(Dev::Plan::DriverIdentity::NotAssignableError) do
      accessor.drive("1", record: "20261223T100000Z-ab12", dispatched: true, watch: true, environment: {})
    end

    Then
    error.message.include?("plan.driver")
    executor.dispatches.empty?
    issues.labels(demo_ref(1)) == ["held"]

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                        | viewer_login
    "an App installation token"  | APP_TOKEN_LOGIN
    "a bot's token"              | -> { "github-actions[bot]" }
  end

  test "the dispatched driver waits on the executor by this machine's `plan.watch_tick` setting — #{what} — and derives again at every tick (dev#1178, dev#1250)" do
    Given "a pass that ends at the second wait, the first being a tick"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = linear_plan_store
    accessor, _issues, executor = build_plan_env(dir, store, ui: ui, settings: settings, dev_yml: dev_yml)
    executor
      .tick
      .finish(demo_ref(10)) do
        store.add("#{REPO}#10", title: "Base", parent: "#{REPO}#1",
          pull_request: PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/30", head: "ai/10-base", merged: true))
      end
      .finish(demo_ref(11)) { store.add("#{REPO}#11", title: "Dependent", parent: "#{REPO}#1", blocked_by: ["#{REPO}#10"], closure: Dev::Plan::Closure::Completed) }

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", dispatched: true, watch: true, environment: {})

    Then "every wait took the tick; the tick's pass said the running node again, and nothing was dispatched twice"
    executor.waits == [tick] * 3
    notes(ui).count("⏳ running     demo#10  Base — fake:#{executor.dispatches.fetch(0).id}") == 2
    executor.dispatches.map(&:node) == [demo_ref(10), demo_ref(11)]

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    what                                                                  | settings                                 | dev_yml                                   | tick
    "thirty seconds unset"                                                | FakePlanSettings.new                     | nil                                       | 30
    "the seconds the setting names"                                       | FakePlanSettings.new(plan_watch_tick: 7) | nil                                       | 7
    "the setting's, over a `plan: watch_tick:` the checkout's dev.yml still carries — a top-level key nothing reads" | FakePlanSettings.new(plan_watch_tick: 7) | "name: demo\nplan:\n  watch_tick: soon\n" | 7
  end

  test "build refuses a `plan.watch_tick` that is not a positive count of seconds before anything is read or lifted (dev#1250)" do
    Given "a machine whose plan.watch_tick is refused at load"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    settings = FakePlanSettings.new
    settings.define_singleton_method(:plan_watch_tick) do
      raise Dev::Settings::InvalidSettingError, "plan.watch_tick is `soon` (from user); it must be a positive count of seconds."
    end
    accessor, issues, executor = build_plan_env(dir, linear_plan_store, ui: ui, settings: settings)
    issues.seed_label(demo_ref(1), "held")

    When
    error = assert_raises(Dev::Settings::InvalidSettingError) { accessor.build("1", watch: true, environment: {}) }

    Then
    error.message == "plan.watch_tick is `soon` (from user); it must be a positive count of seconds."
    ui.rows.empty?
    issues.labels(demo_ref(1)) == ["held"]
    executor.dispatches.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build without --watch dispatches what is ready and exits on the tally, the runs left to GitHub (dev#1106)" do
    Given "a finish scripted that a watching driver would consume"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, _issues, executor = build_plan_env(dir, linear_plan_store, ui: ui)
    executor.finish(demo_ref(10))

    When
    accessor.build("1", environment: {})

    Then "one pass: the base dispatched, the dependent still blocked, nothing waited on"
    executor.dispatches.map(&:node) == [demo_ref(10)]
    executor.in_flight?
    notes(ui).last == "tally: nothing built, failed, busy, held, driven by, not planned or manual"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "drive runs the nodes here through the in-process executor and says --watch is implied; with --watch it says nothing" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, _issues, executor = build_plan_env(dir, linear_plan_store, ui: ui, settings: FakePlanSettings.new(pools: false))
    executor.finish(demo_ref(10), Dev::Plan::Run::Outcome::Failure)

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", watch: watch, environment: {})

    Then "the pools are never read; the dispatches are this machine's; the implication is said only when it applies"
    executor.dispatches.map(&:runner) == ["local"]
    notes(ui).include?("{{i}} --local implies --watch: a node finishes inside this process.") == !watch
    ui.rows.none? { |_kind, text, _depth| text.include?("a driver of") }
    notes(ui).last == "tally — failed: demo#10"
    build_records(dir).record("20261223T100000Z-ab12").status == Dev::Plan::BuildRecord::Status::Finished

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    watch | _
    false | nil
    true  | nil
  end

  test "drive --dispatched runs the nodes through the pool executor and writes the record a watch reads, the command it records `build … --watch` (dev#1213)" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, _issues, executor = build_plan_env(dir, linear_plan_store, ui: ui)
    executor.finish(demo_ref(10), Dev::Plan::Run::Outcome::Failure)

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", dispatched: true, watch: true, environment: {})
    record = build_records(dir).record("20261223T100000Z-ab12")

    Then "the dispatch went to the pool, not this machine; nothing about --local was said; the record holds the stream to its tally"
    executor.dispatches.map(&:runner) == ["ai-build"]
    notes(ui).none? { |note| note.include?("implies --watch") }
    notes(ui).last == "tally — failed: demo#10"
    ui.rows.include?([:spin, "Reading who you are on GitHub", 0])
    record.status == Dev::Plan::BuildRecord::Status::Finished
    record.driver.command == "dev plan build #{REPO}#1 --watch"
    # A dispatched driver reworks nothing (dev#1334): its record keeps no rework rule (dev#1338).
    record.driver.rework.nil?
    record.events.map { |event| event.fetch("event") }.last(2) == ["state", "tally"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "drive --paused writes the record's flag before its first pass and hands the orchestrator the record as its reader: nothing dispatched while the flag holds, " \
       "the stream saying `pause`; the flag lifted under it, the next pass dispatches (dev#1225)" do
    Given "the base's pass already in flight from another driver, so the loop waits on the executor; it ends with a PR, and the flag is lifted as a board's key would between passes"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = linear_plan_store
    accessor, _issues, executor = build_plan_env(dir, store, ui: ui, settings: FakePlanSettings.new(pools: false))
    records = build_records(dir)
    pull_request = PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/30", head: "ai/10-base")
    executor
      .seed(demo_ref(10), Dev::Plan::Run.new(status: Dev::Plan::Run::Status::InProgress, outcome: nil, url: "local:20261223T090000Z-0000"))
      .tick
      .finish(demo_ref(10)) do
        store.add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", pull_request: pull_request)
        records.record("20261223T100000Z-ab12").unpause
      end
      .finish(demo_ref(11), Dev::Plan::Run::Outcome::Failure)

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", environment: {}, paused: true)
    record = records.record("20261223T100000Z-ab12")

    Then "the flag was on the record before the first pass, said once after the checks; the dependent, ready under the flag after the base built, was dispatched only by the pass after the lift"
    driven = record.events.reject { |event| event.fetch("event") == "check" }
    driven.map { |event| event.fetch("event") } ==
      ["pause", "state", "state", "state", "state", "pause", "state", "state", "dispatch", "state", "state", "state", "tally"]
    driven.fetch(0).slice("plan", "paused") == { "plan" => "#{REPO}#1", "paused" => true }
    driven.fetch(5).slice("paused") == { "paused" => false }
    driven.fetch(6).slice("ref", "state") == { "ref" => "#{REPO}#10", "state" => "built" }
    executor.dispatches.map(&:node) == [demo_ref(11)]
    notes(ui).include?("{{i}} paused — every pass derives and reports, nothing dispatched")
    notes(ui).include?("{{i}} driving — the ready nodes dispatch")
    notes(ui).last == "tally — built: demo#10 · failed: demo#11"
    !record.paused?
    record.status == Dev::Plan::BuildRecord::Status::Finished

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#139, *driving is claiming* (dev#1300): the opener's driver over
  # a plan another identity drives is in observe mode — no flag, but what
  # every pass does when the plan's driver is not the identity.
  test "the opener's driver over a plan another identity drives observes: every node derived and said, the pool's run listed by name from the executor, " \
       "nothing dispatched on any pass — the flag lifted under it included — and the rows naming the owner" do
    Given "alice's plan, its base's pass in flight on alice's relay — a run the executor lists by the node's name; the flag lifted as a hand would while it runs"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = linear_plan_store(driver: "alice")
    accessor, issues, executor = build_plan_env(dir, store, ui: ui, settings: FakePlanSettings.new(pools: false))
    records = build_records(dir)
    pull_request = PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/30", head: "ai/10-base")
    executor
      .seed(demo_ref(10), Dev::Plan::Run.new(status: Dev::Plan::Run::Status::InProgress, outcome: nil, url: "https://github.com/#{REPO}/actions/runs/7"))
      .finish(demo_ref(10)) do
        store.add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", pull_request: pull_request)
        records.record("20261223T100000Z-ab12").unpause
      end

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", environment: {}, paused: true)
    record = records.record("20261223T100000Z-ab12")

    Then "the first pass lists alice's run; the pass after the lift reads the base built and the dependent ready — for alice, its driver on the event — never dispatched, nothing claimed"
    executor.dispatches.empty?
    issues.writes == []
    states = record.events.select { |event| event.fetch("event") == "state" }.map { |event| event.values_at("ref", "state", "driver", "run") }
    states == [
      ["#{REPO}#10", "running", "alice", "https://github.com/#{REPO}/actions/runs/7"], ["#{REPO}#11", "blocked", "alice", nil],
      ["#{REPO}#10", "built", "alice", "https://github.com/#{REPO}/actions/runs/7"], ["#{REPO}#11", "ready", "alice", nil],
    ]
    record.events.none? { |event| event["state"] == "driven-by" }
    notes(ui).include?("🟢 ready       demo#11  Dependent")
    notes(ui).none? { |note| note.include?("driven by `alice`") }
    notes(ui).last == "tally — built: demo#10 · driven by: demo#11"
    record.driver.identity == Dev::Plan::DriverIdentity.new(login: OPERATOR)
    !record.paused?
    record.status == Dev::Plan::BuildRecord::Status::Finished

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "drive --attended records the fact and idles at a lull — the first pass starting nothing, the loop asleep for the tick until a hand readies the plan; " \
       "unattended, the same lull is the tally; --attended with --dispatched is refused before any record (dev#1232)" do
    Given "a plan whose base is held, a seven-second tick, and a hand that merges both nodes' PRs as the attended driver sleeps through its first tick"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = held_base_plan_store
    settings = FakePlanSettings.new(pools: false, plan_watch_tick: 7)
    ticks = []
    hand = lambda do |seconds|
      ticks << seconds
      store.add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", pull_request: PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/30", head: "ai/10", merged: true))
      store.add("#{REPO}#11", title: "Dependent", parent: "#{REPO}#1", blocked_by: ["#{REPO}#10"], pull_request: PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/31", head: "ai/11", merged: true))
    end
    accessor, _issues, executor = build_plan_env(dir, store, ui: ui, settings: settings, sleeper: hand)
    unattended_ui = RecordingUi.new
    unattended, _issues, _executor = build_plan_env(dir, held_base_plan_store, ui: unattended_ui, settings: settings, sleeper: hand)
    dispatched, _issues, _executor = build_plan_env(dir, held_base_plan_store, settings: settings, sleeper: hand)

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", attended: true, environment: {})
    record = build_records(dir).record("20261223T100000Z-ab12")
    unattended.drive("1", record: "20261223T100000Z-ab13", environment: {})
    refused = assert_raises(Dev::Plan::Accessor::UsageError) do
      dispatched.drive("1", record: "20261223T100000Z-ab14", dispatched: true, attended: true, environment: {})
    end

    Then "the attended driver slept the tick through, in the one-second slices its wake is asked at (dev#1281); its record says so; its stream holds the lull's pass, the pass after the sleep reading both done, and the tally; the unattended driver tallied its first pass; the refusal left no record"
    ticks == [1] * 7
    record.driver.attended
    JSON.parse((record.dir / "driver.json").read).fetch("attended") == true
    record.events.reject { |event| event.fetch("event") == "check" }.map { |event| [event.fetch("event"), event["state"]] } ==
      [["state", "held"], ["state", "blocked"], ["state", "done"], ["state", "done"], ["tally", nil]]
    executor.dispatches.empty?
    notes(ui).last == "tally: nothing built, failed, busy, held, driven by, not planned or manual"
    record.status == Dev::Plan::BuildRecord::Status::Finished
    unattended_record = build_records(dir).record("20261223T100000Z-ab13")
    !unattended_record.driver.attended
    unattended_record.events.reject { |event| event.fetch("event") == "check" }.map { |event| [event.fetch("event"), event["state"]] } ==
      [["state", "held"], ["state", "blocked"], ["tally", nil]]
    notes(unattended_ui).last == "tally — held: demo#10"
    refused.message == "1: a dispatched driver cannot be attended — nothing at its lull would end it"
    build_records(dir).all.map(&:id).sort == ["20261223T100000Z-ab12", "20261223T100000Z-ab13"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build --watch in a job is the job: the driver runs in this process and writes no record (dev#1213)" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, _issues, executor = build_plan_env(dir, linear_plan_store, ui: ui)
    executor.finish(demo_ref(10), Dev::Plan::Run::Outcome::Failure)

    When
    accessor.build("1", watch: true, environment: driver_job_env)

    Then
    executor.dispatches.map(&:node) == [demo_ref(10)]
    notes(ui).last == "tally — failed: demo#10"
    build_records(dir).all.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "drive sweeps on start (dev#1196): finished and abandoned records last written past the cache TTL go, a younger one and a running one whatever " \
       "its age stay; a released node lock goes, one another process holds stays, and so for the tick locks (plans#139); the listing afterwards is what remains, the driver's own record among it" do
    Given "four records — finished and old, abandoned and old, finished and young, running and old — three node lock files, one held from a child, and two tick locks, one held"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, _issues, _executor = build_plan_env(dir, linear_plan_store, ui: ui)
    records = build_records(dir)
    dead_pid = spawn("true").tap { |pid| Process.wait(pid) }
    eight_days_ago = Time.now - 8 * 86_400
    old_finished = records.create(id: "20261215T100000Z-0001", driver: driver_facts(started_at: Time.utc(2026, 12, 15, 15)))
    old_finished.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: { demo_ref(10) => Dev::Plan::State::Built }))
    age_record(old_finished, at: eight_days_ago)
    old_abandoned = records.create(id: "20261215T110000Z-0002", driver: driver_facts(started_at: Time.utc(2026, 12, 15, 16), pid: dead_pid))
    age_record(old_abandoned, at: eight_days_ago)
    young_finished = records.create(id: "20261223T100000Z-0003", driver: driver_facts(started_at: Time.utc(2026, 12, 23, 15)))
    young_finished.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: { demo_ref(10) => Dev::Plan::State::Built }))
    old_running = records.create(id: "20261214T100000Z-0004", driver: driver_facts(started_at: Time.utc(2026, 12, 14, 15)))
    age_record(old_running, at: eight_days_ago)
    locks = node_locks(dir)
    locks.acquire(demo_ref(10)).close
    locks.acquire(Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/other", number: 4)).close
    holder = ChildLockHolder.new(locks.path(demo_ref(11))).hold
    ticks = tick_locks(dir)
    ticks.acquire(demo_ref(2)).close
    tick_holder = ChildLockHolder.new(ticks.path(Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/other", number: 5))).hold
    repos = repository_locks(dir)
    repos.take("d3mlabs--demo").close
    repo_holder = ChildLockHolder.new(repos.path("d3mlabs--other")).hold
    listing_ui = RecordingUi.new
    listing, _issues, _executor = build_plan_env(dir, linear_plan_store, ui: listing_ui)

    When
    accessor.drive("1", record: "20261223T120000Z-ab12", dry: true, environment: {})
    listing.watch

    Then "the two old finished or abandoned records are gone with the released locks of all three kinds; the rest stands, the new driver's record beside it " \
         "and the tick lock its own pass held"
    records.all.map(&:id).sort == ["20261214T100000Z-0004", "20261223T100000Z-0003", "20261223T120000Z-ab12"]
    !old_finished.dir.exist?
    !old_abandoned.dir.exist?
    locks.dir.children.map { |path| path.basename.to_s } == ["d3mlabs--demo--11.lock"]
    ticks.dir.children.map { |path| path.basename.to_s }.sort == ["d3mlabs--demo--1.lock", "d3mlabs--other--5.lock"]
    repos.dir.children.map { |path| path.basename.to_s } == ["d3mlabs--other.lock"]
    notes(listing_ui).map { |row| row[/— (\S+)/, 1] } == ["20261223T120000Z-ab12", "20261223T100000Z-0003", "20261214T100000Z-0004"]
    notes(listing_ui).none? { |row| row.include?("next build removes it") }

    Cleanup
    holder.release
    tick_holder.release
    repo_holder.release
    FileUtils.rm_rf(dir)
  end

  test "a local driver's pass holds the plan's tick lock (plans#139): a second driver of the plan on this machine is told once that it waits, passes once the " \
       "first's pass ends, and the lock is free after; a driver of another plan is never held" do
    Given "the plan's tick lock held from a child, as a driver mid-pass holds it; the report lets the child go, as that pass ending would"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, _issues, _executor = build_plan_env(dir, linear_plan_store, ui: ui)
    ticks = tick_locks(dir)
    FileUtils.mkdir_p(ticks.dir)
    holder = ChildLockHolder.new(ticks.path(demo_ref(1))).hold
    ui.define_singleton_method(:note) do |text|
      holder.release if text.include?("waiting for another driver")
      super(text)
    end

    When
    accessor.drive("1", record: "20261223T120000Z-ab12", dry: true, environment: {})
    free_after = ticks.acquire(demo_ref(1))

    Then "the wait was said once, naming the plan and the listing verb; the pass ran; the lock is this process's to take afterwards"
    notes(ui).count { |row| row.include?("waiting for another driver of #{REPO}#1 on this machine to end its pass — `dev plan watch` lists it") } == 1
    build_records(dir).all.map(&:id) == ["20261223T120000Z-ab12"]
    free_after.is_a?(File)

    Cleanup
    free_after&.close
    holder.release
    FileUtils.rm_rf(dir)
  end

  test "the local driver pulls the reach into .cursor/plans/ before its first pass — one pulled file per reached node — and rewrites every file's " \
       "store: block after each pass: the second pass's headers carry the first pass's outcome and a later read_at over the same bodies (plans#137)" do
    Given "a linear plan driven here over two passes, a clock that ticks per read, and an executor that notes the files as each pass dispatches"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = linear_plan_store
    reads = -1
    accessor, _issues, executor, plans_dir = build_plan_env(dir, store, ui: ui, clock: -> { READ_AT + (reads += 1) })
    merged = PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/30", head: "ai/10-base", merged: true)
    executor
      .finish(demo_ref(10)) { store.add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", pull_request: merged) }
      .finish(demo_ref(11)) { store.add("#{REPO}#11", title: "Dependent", parent: "#{REPO}#1", blocked_by: ["#{REPO}#10"], closure: Dev::Plan::Closure::Completed) }
    at_dispatch = []
    dispatching = executor.method(:dispatch)
    files_now = -> { plan_files(plans_dir).to_h { |path| [path.basename.to_s, plan_content(path)] } }
    executor.define_singleton_method(:dispatch) do |dispatch|
      at_dispatch << files_now.call
      dispatching.call(dispatch)
    end

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", watch: true, environment: {})

    Then "the three files stood before the first dispatch, read at the first tick; by the second pass's dispatch they carry the first pass's read — the second " \
         "tick, the base still without its PR — over the same bodies; the tally's pass refreshed last: every file read at the fourth tick, the base's merge " \
         "and the dependent's closure recorded, the bodies the issues'"
    at_dispatch.size == 2
    at_dispatch.fetch(0).keys == %w[gh-1-plan.plan.md gh-10-base.plan.md gh-11-dependent.plan.md]
    at_dispatch.fetch(0).values.map { |plan| plan.header.store.read_at }.uniq == ["2026-12-29T03:20:14Z"]
    at_dispatch.fetch(1).values.map { |plan| plan.header.store.read_at }.uniq == ["2026-12-29T03:20:15Z"]
    at_dispatch.fetch(1).fetch("gh-10-base.plan.md").header.store.pull_request.nil?
    at_dispatch.fetch(1).values.map(&:body) == at_dispatch.fetch(0).values.map(&:body)
    at_dispatch.fetch(1).fetch("gh-1-plan.plan.md").header.store.sub_issues == [demo_ref(10), demo_ref(11)]
    plan_files(plans_dir).map { |path| plan_content(path).header.store.read_at }.uniq == ["2026-12-29T03:20:17Z"]
    plan_content(plans_dir / "gh-10-base.plan.md").header.store.pull_request == merged
    plan_content(plans_dir / "gh-11-dependent.plan.md").header.store.closure == Dev::Plan::Closure::Completed
    plan_files(plans_dir).map { |path| plan_content(path).body } == ["# Plan\n\nA bug.\n", "# Base\n\nA bug.\n", "# Dependent\n\nA bug.\n"]
    # The files are the fact; the log stays the stream's render, nothing said of them (dev#1155).
    notes(ui).none? { |note| note.include?(plans_dir.to_s) }
    notes(ui).last.start_with?("tally")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a reached file whose body the operator edited keeps that body and its sync point through the driver's passes; its header takes the pass's facts (plans#137)" do
    Given "the plan's file as a driver of the held plan left it — a lull's one pass — edited before the base is released and a building driver starts"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    store = held_base_plan_store
    now = Time.now.utc.floor
    reads = -1
    accessor, _issues, executor, plans_dir = build_plan_env(dir, store, clock: -> { now + (reads += 1) })
    accessor.drive("1", record: "20261223T100000Z-0001", watch: true, environment: {})
    path = plans_dir / "gh-1-plan.plan.md"
    pulled = plan_content(path)
    path.write(path.read.sub("A bug.\n", "A bug.\n\nMine, not yet pushed.\n"))
    store.add("#{REPO}#10", title: "Base", parent: "#{REPO}#1")
    executor.finish(demo_ref(10), Dev::Plan::Run::Outcome::Failure)

    When
    accessor.drive("1", record: "20261223T100000Z-0002", watch: true, environment: {})

    Then "the body and synced_at are the operator's; read_at is the last pass's — the pre-pull and two passes past the first driver's; the nodes' files stand beside it"
    plan_content(path).body == "# Plan\n\nA bug.\n\nMine, not yet pushed.\n"
    plan_content(path).header.synced_at == pulled.header.synced_at
    pulled.header.store.read_at == (now + 1).iso8601
    plan_content(path).header.store.read_at == (now + 4).iso8601
    plan_content(plans_dir / "gh-10-base.plan.md").header.store.read_at == (now + 4).iso8601
    plan_files(plans_dir).map { |file| file.basename.to_s } == %w[gh-1-plan.plan.md gh-10-base.plan.md gh-11-dependent.plan.md]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a driver of a held plan — what open starts — writes the reach before its first pass and, finding a node's pulled file, keeps its body and the " \
       "editor's decorations, the header refreshed (plans#137)" do
    Given "a first driver's files, the base's then given a session comment and frontmatter"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    now = Time.now.utc.floor
    reads = -1
    accessor, _issues, executor, plans_dir = build_plan_env(dir, held_base_plan_store, clock: -> { now + (reads += 1) })
    accessor.drive("1", record: "20261223T100000Z-0001", watch: true, environment: {})
    path = plans_dir / "gh-10-base.plan.md"
    pulled = plan_content(path)
    path.write("<!-- 0f8fad5b-d9cb-469f-a165-70867728950e -->\n---\nname: Base\n---\n\n#{path.read}")
    decorated = plan_content(path)

    When
    accessor.drive("1", record: "20261223T100000Z-0002", watch: true, environment: {})

    Then "nothing dispatched; the base's file keeps its body, its decorations and its sync point under a newer read_at, in canonical order; the other two files stand"
    executor.dispatches.empty?
    plan_content(path).body == pulled.body
    plan_content(path).header.synced_at == pulled.header.synced_at
    pulled.header.store.read_at == (now + 1).iso8601
    plan_content(path).header.store.read_at == (now + 3).iso8601
    plan_content(path).session_comment == "<!-- 0f8fad5b-d9cb-469f-a165-70867728950e -->\n"
    plan_content(path).frontmatter == decorated.frontmatter
    decorated.frontmatter.start_with?("---\nname: Base\n---\n")
    path.read.start_with?("<!-- ai-flow\nissue: #{REPO}#10\n")
    plan_files(plans_dir).map { |file| file.basename.to_s } == %w[gh-1-plan.plan.md gh-10-base.plan.md gh-11-dependent.plan.md]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the driver writes the reach beyond the plan's subtree: an external blocker's file lands under .cursor/plans/ beside the plan's own (plans#137)" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    store = two_plan_store
    accessor, _issues, executor, plans_dir = build_plan_env(dir, store)
    executor.finish(demo_ref(20)) { store.add("#{REPO}#20", title: "Prereq", parent: "#{REPO}#2", closure: Dev::Plan::Closure::Completed) }
      .finish(demo_ref(10)) { store.add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", blocked_by: ["#{REPO}#20"], closure: Dev::Plan::Closure::Completed) }

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", watch: true, reach: true, environment: {})

    Then
    plan_files(plans_dir).map { |file| file.basename.to_s } == %w[gh-1-plan.plan.md gh-10-base.plan.md gh-2-other-plan.plan.md gh-20-prereq.plan.md]
    plan_content(plans_dir / "gh-20-prereq.plan.md").header.store.parent == demo_ref(2)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a dry driver writes no plan file: it derives and reports, and .cursor/plans/ is as it was (plans#137)" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, _issues, _executor, plans_dir = build_plan_env(dir, linear_plan_store)

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", dry: true, environment: {})

    Then
    !plans_dir.exist?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "drive's sweep on start takes the plan files a driver left past the cache TTL and nobody edited, and nothing else (plans#137)" do
    Given "a reach a driver of the held plan wrote eight days ago; one of its files edited since; one file written without a driver, so without a store: block"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    eight_days_ago = Time.now - (8 * 86_400)
    reads = [eight_days_ago, eight_days_ago]
    store = held_base_plan_store.add("#{REPO}#3", title: "Fresh leaf")
    accessor, _issues, _executor, plans_dir = build_plan_env(dir, store, clock: -> { reads.shift || Time.now })
    accessor.drive("1", record: "20261215T100000Z-0001", watch: true, environment: {})
    edited = plans_dir / "gh-11-dependent.plan.md"
    edited.write(edited.read + "\nMine.\n")
    by_hand = Dev::Plan::Header.new(owner_repo: REPO, number: 99, synced_at: "2026-12-01T00:00:00Z")
    Dev::Plan::Content.new(header: by_hand, frontmatter: nil, body: "# By hand\n").write(plans_dir / "gh-99-by-hand.plan.md")
    before = plan_files(plans_dir).map { |file| file.basename.to_s }

    When "a dry driver of another ref starts — it writes no file of its own"
    accessor.drive("3", record: "20261229T100000Z-0002", dry: true, environment: {})

    Then "the plan's and the base's files went; the edited dependent and the hand-written file stay"
    before == %w[gh-1-plan.plan.md gh-10-base.plan.md gh-11-dependent.plan.md gh-99-by-hand.plan.md]
    plan_files(plans_dir).map { |file| file.basename.to_s } == %w[gh-11-dependent.plan.md gh-99-by-hand.plan.md]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build without --local refuses when no pool is configured, before anything is read or lifted" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, issues, executor = build_plan_env(dir, linear_plan_store, ui: ui, settings: FakePlanSettings.new(pools: false))
    issues.seed_label(demo_ref(1), "held")

    When
    accessor.build("1", environment: {})

    Then
    raises Dev::Settings::MissingSettingError
    executor.dispatches.empty?
    issues.labels(demo_ref(1)) == ["held"]
    ui.rows.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#139 retired `plan.driver_runner`: the settings report it set as
  # an unused alias, and the verbs that used to read it say so first —
  # before the pool check, so the note lands even on a refusal.
  test "#{verb} says a retired `plan.driver_runner` is unused once, as the settings report it, before the pool it would have needed (plans#139)" do
    Given "the settings reporting the alias set, and no pool"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    unused = Dev::Settings::UnusedAlias.new(
      key: "plan.driver_runner", env: "DEV_PLAN_DRIVER_RUNNER", value: "ai-orchestrator", source: :system, reason: "no driver is dispatched to any pool",
    )
    settings = FakePlanSettings.new(pools: false, unused_aliases: [unused])
    accessor = watcher_env(dir, ui: ui, screen: FakeScreen.new(keys: [], size: [10, 120]), executor: FakePlanExecutor.new, settings: settings)

    When
    error = assert_raises(Dev::Settings::MissingSettingError) { accessor.public_send(verb, "1", environment: {}) }

    Then
    error.message == "no runner label configured for `plan.runner`"
    notes(ui) == ["{{!}} #{unused.line}"]
    notes(ui).fetch(0).start_with?("{{!}} plan.driver_runner is set to `ai-orchestrator` (from system) and unused: ")

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    verb   | _
    :build | 0
    :open  | 0
  end

  test "a hosted driver takes the event's sender and its run from the job — the sender the requester of a node with no human assigned (dev#1298) — drives as the host's `plan.driver`, asks GitHub nothing about itself and refuses no running driver" do
    Given "a driver of the plan already in flight, as the job's own listing would show its concurrency-group predecessor; a host whose token is the App's"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    executor = FakePlanExecutor.new.seed(
      demo_ref(1), Dev::Plan::Run.new(status: Dev::Plan::Run::Status::InProgress, outcome: nil, url: "https://github.com/#{REPO}/actions/runs/700"),
    )
    accessor, issues, _executor = build_plan_env(
      dir, linear_plan_store(driver: BUILD_USER), ui: ui, executor: executor, settings: FakePlanSettings.new(plan_driver: BUILD_USER),
    )
    issues.define_singleton_method(:viewer_login) { APP_TOKEN_LOGIN.call }

    When
    accessor.build("1", environment: driver_job_env)

    Then
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.requester.logins, dispatch.driver.login, dispatch.runner, dispatch.driver_run] } ==
      [[demo_ref(10), ["JPDuchesne"], BUILD_USER, "ai-build", "https://github.com/#{REPO}/actions/runs/777"]]
    ui.rows.none? { |_kind, text, _depth| text == "Reading who you are on GitHub" || text.include?("a driver of") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a hosted driver on a host without `plan.driver` is refused as not assignable — the App's token has no login to drive as — naming the setting, with nothing dispatched or lifted" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, issues, executor = build_plan_env(dir, linear_plan_store, ui: ui)
    issues.define_singleton_method(:viewer_login) { APP_TOKEN_LOGIN.call }
    issues.seed_label(demo_ref(1), "held")

    When
    error = assert_raises(Dev::Plan::DriverIdentity::NotAssignableError) { accessor.build("1", environment: driver_job_env) }

    Then
    error.message.include?("plan.driver is unset and the token has no user login to drive as (#{APP_TOKEN_REFUSAL})")
    error.message.include?("set plan.driver (DEV_PLAN_DRIVER, the user file, or the system file the deployment installs)")
    executor.dispatches.empty?
    issues.labels(demo_ref(1)) == ["held"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a laptop driver finds a driver of the plan #{status.serialize} on GitHub and refuses with its link, lifting nothing" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    run = Dev::Plan::Run.new(status: status, outcome: nil, url: "https://github.com/#{REPO}/actions/runs/700")
    accessor, issues, executor = build_plan_env(dir, linear_plan_store, ui: ui, executor: FakePlanExecutor.new.seed(demo_ref(1), run))
    issues.seed_label(demo_ref(1), "held")

    When
    accessor.build("1", environment: {})

    Then
    error = raises(Dev::Plan::Accessor::DriverRunningError)
    error.message == "a driver of #{REPO}#1 is #{said} on GitHub — https://github.com/#{REPO}/actions/runs/700; " \
      "it dispatches the plan's nodes as they become ready. Watch it there."
    executor.dispatches.empty?
    issues.labels(demo_ref(1)) == ["held"]

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    status                                  | said
    Dev::Plan::Run::Status::Queued          | "queued"
    Dev::Plan::Run::Status::InProgress      | "in progress"
  end

  test "a driver of the plan that ended is no refusal: the laptop driver re-derives and goes on" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    run = Dev::Plan::Run.new(status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Success, url: "https://github.com/#{REPO}/actions/runs/700")
    accessor, _issues, executor = build_plan_env(dir, linear_plan_store, executor: FakePlanExecutor.new.seed(demo_ref(1), run))

    When
    accessor.build("1", environment: {})

    Then
    executor.dispatches.map(&:node) == [demo_ref(10)]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a leaf's own run is the node's, not a driver's: building the leaf reads it as running and refuses nothing" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    run = Dev::Plan::Run.new(status: Dev::Plan::Run::Status::InProgress, outcome: nil, url: "https://github.com/#{REPO}/actions/runs/701")
    accessor, _issues, executor = build_plan_env(dir, linear_plan_store, ui: ui, executor: FakePlanExecutor.new.seed(demo_ref(10), run))

    When
    accessor.build("10", environment: {})

    Then
    executor.dispatches.empty?
    notes(ui).include?("⏳ running     demo#10  Base — https://github.com/#{REPO}/actions/runs/701")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build lifts the hold on the ref it was given and says so; a held plan --reach enters stays held" do
    Given "the plan itself is held, and so is the other plan its node waits on"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = two_plan_store.add("#{REPO}#2", title: "Other plan", labels: ["held"], assignees: [OPERATOR])
    accessor, issues, executor = build_plan_env(dir, store, ui: ui)
    issues.seed_label(demo_ref(1), "held")
    issues.seed_label(demo_ref(2), "held")

    When
    accessor.build("1", reach: true, environment: {})

    Then "#1's label is gone and #2's stays; the held prerequisite never ran and #10 waits on it"
    issues.labels(demo_ref(1)) == []
    issues.labels(demo_ref(2)) == ["held"]
    ui.rows.include?([:spin, "Driving from #{REPO}#1", 1])
    notes(ui).include?("{{v}} lifted the hold on #{REPO}#1 — its nodes may run; a held plan it reaches stays held.")
    executor.dispatches.empty?
    notes(ui).include?("⛔ blocked     demo#10  Base")
    notes(ui).include?("                        ↳ blocked by demo#20 (held by its plan)")
    notes(ui).include?("⏸️ held        demo#20  Prereq (demo#2)")
    notes(ui).include?("                        ↳ held by its plan")
    notes(ui).last == "tally — held: demo#20"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#133: a build of the ref lifts `failed` on it as it lifts the hold
  # — the retry that also starts the node. The store follows the label
  # writes here, so the leaf derives `failed` until the lift and the
  # dispatch proves the lift preceded the first pass.
  test "build of a leaf labelled #{labels.join(" and ")} clears the marks on its ref before the first pass and says so" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = FakePlanStore.new.add("#{REPO}#7", title: "A bug", labels: labels, assignees: [OPERATOR])
    accessor, issues, executor = build_plan_env(dir, store, ui: ui)
    labels.each { |name| issues.seed_label(demo_ref(7), name) }
    issues.define_singleton_method(:remove_label) do |ref, name|
      super(ref, name).tap { |after| store.add("#{REPO}#7", title: "A bug", labels: after, assignees: [OPERATOR]) }
    end

    When
    accessor.build("7", environment: {})

    Then
    issues.labels(demo_ref(7)) == []
    executor.dispatches.map(&:node) == [demo_ref(7)]
    notes(ui).include?("{{v}} cleared `failed` on #{REPO}#7 — it may run again.")
    notes(ui).include?("{{v}} lifted the hold on #{REPO}#7 — its nodes may run; a held plan it reaches stays held.") == labels.include?("held")

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    labels             | _
    ["failed"]         | nil
    ["held", "failed"] | nil
  end

  test "build --dry would lift the hold and clear `failed` and would dispatch, doing none of it" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, issues, executor = build_plan_env(dir, linear_plan_store, ui: ui)
    issues.seed_label(demo_ref(1), "held")
    issues.seed_label(demo_ref(1), "failed")

    When
    accessor.build("1", dry: true, environment: {})

    Then
    issues.labels(demo_ref(1)) == ["held", "failed"]
    executor.dispatches.empty?
    notes(ui).include?("would lift the hold on #{REPO}#1")
    notes(ui).include?("would clear `failed` on #{REPO}#1")
    notes(ui).include?("would dispatch demo#10 of demo#1")
    !notes(ui).include?("{{i}} --local implies --watch: a node finishes inside this process.")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#139, *driving is claiming* (dev#1296): `build <ref>` goes through
  # BoardActs#drive — the claim when the plan is nobody's, the refusal
  # naming whose it is — before anything is lifted or started.
  test "build of a plan nobody drives claims it for the driving identity, says so in one line, and drives it: the nodes read the login" do
    Given "a plan with no assignee; the store follows the assignee write, as GitHub does"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = linear_plan_store(driver: OPERATOR)
    store.add("#{REPO}#1", title: "Plan", assignees: [])
    accessor, issues, executor = build_plan_env(dir, store, ui: ui)
    issues.define_singleton_method(:assign) do |ref, login|
      super(ref, login).tap { |after| store.add("#{REPO}#1", title: "Plan", assignees: after) }
    end

    When
    accessor.build("1", environment: {})

    Then
    issues.writes.include?([:assign, "#{REPO}#1", OPERATOR])
    issues.assignees(demo_ref(1)) == [OPERATOR]
    ui.rows.include?([:spin, "Driving from #{REPO}#1", 1])
    notes(ui).include?("{{v}} claimed #{REPO}#1 for `#{OPERATOR}` — its driver until released")
    executor.dispatches.map(&:node) == [demo_ref(10)]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build of a plan another identity drives is refused naming the login — nothing claimed, lifted or started — the plan's row on the stream first" do
    Given "alice's plan, held"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, issues, executor = build_plan_env(dir, linear_plan_store(plan_labels: ["held"], driver: "alice"), ui: ui)
    issues.seed_label(demo_ref(1), "held")

    When
    error = assert_raises(Dev::Plan::Accessor::DrivenByAnotherError) { accessor.build("1", environment: {}) }

    Then
    error.message == "#{REPO}#1 is driven by `alice`"
    issues.writes == []
    issues.labels(demo_ref(1)) == ["held"]
    executor.dispatches.empty?
    notes(ui).include?("⏸️ held        demo#1  Plan")
    notes(ui).none? { |note| note.include?("driven-by") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build --json of a plan another identity drives writes the plan's derived state with the login as `driver` before refusing — never a `driven-by` state" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    out = StringIO.new
    accessor, = build_plan_env(dir, linear_plan_store(driver: "alice"), ui: RecordingUi.new)

    When
    assert_raises(Dev::Plan::Accessor::DrivenByAnotherError) { accessor.build("1", json: true, out: out, err: StringIO.new, environment: {}) }

    Then
    events = out.string.lines.map { |line| JSON.parse(line) }.reject { |event| event.fetch("event") == "check" }
    events.map { |event| event.values_at("event", "ref", "state", "driver") } == [["state", "#{REPO}#1", "ready", "alice"]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a claim whose readback lacks the login is the hold error, the port's words; a claim another relay wins is refused as theirs" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    store = linear_plan_store
    store.add("#{REPO}#1", title: "Plan", assignees: [])
    accessor, issues, executor = build_plan_env(dir, store, ui: RecordingUi.new)
    issues.stick_assignees!
    raced_dir = Dir.mktmpdir("ai-flow-acc-test-")
    raced, raced_issues, = build_plan_env(raced_dir, store, ui: RecordingUi.new)
    raced_issues.seed_assignee(demo_ref(1), "bob")

    When
    stuck = assert_raises(Dev::Plan::Accessor::HoldError) { accessor.build("1", environment: {}) }
    won = assert_raises(Dev::Plan::Accessor::DrivenByAnotherError) { raced.build("1", environment: {}) }

    Then
    stuck.message == "#{REPO}#1 could not be driven from — #{OPERATOR} could not be assigned to #{REPO}#1: not among its assignees after the write"
    won.message == "#{REPO}#1 is driven by `bob` after the write"
    executor.dispatches.empty?

    Cleanup
    FileUtils.rm_rf(dir)
    FileUtils.rm_rf(raced_dir)
  end

  test "build --dry of a plan #{label} says what a build would do about its driver, claiming nothing" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = linear_plan_store
    store.add("#{REPO}#1", title: "Plan", assignees: assignees)
    accessor, issues, executor = build_plan_env(dir, store, ui: ui)

    When
    accessor.build("1", dry: true, environment: {})

    Then
    issues.writes == []
    executor.dispatches.empty?
    notes(ui).include?("{{i}} would claim #{REPO}#1 for `#{OPERATOR}`") == (assignees == [])
    notes(ui).include?("{{i}} #{REPO}#1 is driven by `alice` — a build would refuse") == (assignees == ["alice"])

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                    | assignees
    "nobody drives"          | []
    "the operator drives"    | ["operator"]
    "alice drives"           | ["alice"]
  end

  test "build --reach claims a blocker in a plan nobody drives and runs it; one another identity drives is waited on, the owner named" do
    Given "demo#1's node waits on demo#20 of demo#2, handed to nobody, and on demo#30 of demo#3, alice's; the store follows the assignee write"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = FakePlanStore.new
      .add("#{REPO}#1", title: "Plan", assignees: [OPERATOR])
      .add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", blocked_by: ["#{REPO}#20", "#{REPO}#30"])
      .add("#{REPO}#2", title: "Other plan")
      .add("#{REPO}#20", title: "Prereq", parent: "#{REPO}#2")
      .add("#{REPO}#3", title: "Alice's plan", assignees: ["alice"])
      .add("#{REPO}#30", title: "Her prereq", parent: "#{REPO}#3")
    accessor, issues, executor = build_plan_env(dir, store, ui: ui)
    issues.define_singleton_method(:assign) do |ref, login|
      super(ref, login).tap { |after| store.add("#{REPO}#20", title: "Prereq", parent: "#{REPO}#2", assignees: after) }
    end

    When
    accessor.build("1", reach: true, environment: {})

    Then "demo#20 is claimed and dispatched; demo#30 is alice's — an external blocker, never started, its row naming her"
    issues.writes == [[:assign, "#{REPO}#20", OPERATOR]]
    executor.dispatches.map(&:node) == [demo_ref(20)]
    notes(ui).include?("{{i}} enters demo#2 — runs demo#20")
    notes(ui).include?("{{i}} waits on demo#3 — demo#30 (driven by `alice`)")
    notes(ui).include?("🟢 ready       demo#30  Her prereq (demo#3)")
    notes(ui).include?("                        ↳ blocked by demo#20 (ready), demo#30 (ready)")
    notes(ui).none? { |note| note.include?("driven-by") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # An accessor whose executor factory records the jobs cap it is handed.
  def jobs_cap_env(dir, ui:, settings:, received:)
    project = Dir.mktmpdir("repo-", dir)
    FileUtils.mkdir_p(File.join(project, ".git"))
    issues = FakePlanIssues.new
    issues.define_singleton_method(:viewer_login) { "operator" }
    executor = FakePlanExecutor.new
    Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: Pathname.new(project), ui: ui, issues: issues, settings: settings,
      host_service: NoopHostService.new, store: linear_plan_store,
      executor_factory: lambda { |_local, jobs, _err, _ui, _record|
        received << jobs
        executor
      },
      build_records: build_records(dir), node_locks: node_locks(dir), tick_locks: tick_locks(dir), repository_locks: repository_locks(dir), screen_factory: -> { nil },
    )
  end

  test "drive resolves its jobs cap — #{label} — hands it to the executor, says it under --dry and records the flag alone (dev#1153)" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    received = []
    accessor = jobs_cap_env(dir, ui: ui, settings: FakePlanSettings.new(plan_jobs: setting), received: received)

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", dry: true, jobs: flag, environment: {})

    Then
    received == [expected_limit]
    notes(ui).include?("jobs: #{printed}")
    build_records(dir).all.map { |record| record.driver.command } == ["dev plan build #{REPO}#1 --local --dry#{" --jobs #{flag}" if flag}"]

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                                      | flag | setting | expected_limit | printed
    "no --jobs and no plan.jobs: the frontier" | nil  | nil     | nil            | "all ready"
    "plan.jobs 2 caps the machine"             | nil  | 2       | 2              | "2 (plan.jobs)"
    "--jobs 3 wins over plan.jobs 2"           | 3    | 2       | 3              | "3 (--jobs)"
    "--jobs 3 wins over no setting"            | 3    | nil     | 3              | "3 (--jobs)"
  end

  test "a plan.jobs that is not a positive count refuses a local driver before anything runs or is recorded; --jobs N never reads it (dev#1153)" do
    Given "a machine whose plan.jobs is refused at load"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    settings = FakePlanSettings.new
    settings.define_singleton_method(:plan_jobs) { raise Dev::Settings::InvalidSettingError, "plan.jobs is `0` (from user); it must be a positive count." }
    received = []
    accessor = jobs_cap_env(dir, ui: RecordingUi.new, settings: settings, received: received)

    When "a driver with --jobs, then one without"
    accessor.drive("1", record: "20261223T100000Z-ab12", dry: true, jobs: 2, environment: {})
    error = assert_raises(Dev::Settings::InvalidSettingError) do
      accessor.drive("1", record: "20261223T100000Z-ab13", dry: true, environment: {})
    end

    Then "the flagged build ran under its flag; the other was refused naming the key and the value, with no record left"
    received == [2]
    error.message == "plan.jobs is `0` (from user); it must be a positive count."
    build_records(dir).all.size == 1

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build --dry off --local says nothing of jobs: the dispatching executor has no cap, and the factory is handed none" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    received = []
    accessor = jobs_cap_env(dir, ui: ui, settings: FakePlanSettings.new(plan_jobs: 2), received: received)

    When
    accessor.build("1", dry: true, environment: {})

    Then
    received == [nil]
    notes(ui).none? { |note| note.start_with?("jobs:") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "drive without an injected executor drives through the in-process one over this checkout (dry: it runs nothing)" do
    Given "an accessor with the default executor factory, over a store whose node is in this repo"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    project = Dir.mktmpdir("repo-", dir)
    FileUtils.mkdir_p(File.join(project, ".git"))
    issues = FakePlanIssues.new
    issues.define_singleton_method(:viewer_login) { "operator" }
    store = linear_plan_store.add("d3mlabs/elsewhere#5", title: "Far", parent: "#{REPO}#1")
    checkouts = Dev::Plan::Checkouts.new(project_root: Pathname.new(project), origin_repo: REPO, repository_locks: repository_locks(dir), search_root: Pathname(dir) / "src")
    accessor = Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: Pathname.new(project), ui: ui, issues: issues, settings: FakePlanSettings.new,
      host_service: NoopHostService.new, store: store, build_records: build_records(dir), node_locks: node_locks(dir), tick_locks: tick_locks(dir), repository_locks: repository_locks(dir), checkouts: checkouts,
      screen_factory: -> { nil },
    )

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", dry: true, environment: {})

    Then "this repo's node would run; the node in a repo with no checkout here is a placeholder; a dry local driver leaves a record too, its command saying so"
    notes(ui).include?("would dispatch demo#10 of demo#1")
    notes(ui).include?("⚠️ placeholder elsewhere#5  Far")
    build_records(dir).all.map { |record| record.driver.command } == ["dev plan build #{REPO}#1 --local --dry"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build without --local drives through the dispatched executor over the plan workflow; a node in a repo without the stub is a placeholder (dry)" do
    Given "an accessor with the default executor factory over a fake GitHub Actions where this repo carries the stub and another does not"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    project = Dir.mktmpdir("repo-", dir)
    FileUtils.mkdir_p(File.join(project, ".git"))
    issues = FakePlanIssues.new
    issues.define_singleton_method(:viewer_login) { "operator" }
    actions = FakePlanActions.new(carrying: [REPO])
    store = linear_plan_store.add("d3mlabs/elsewhere#5", title: "Far", parent: "#{REPO}#1")
    accessor = Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: Pathname.new(project), ui: ui, issues: issues, settings: FakePlanSettings.new,
      host_service: NoopHostService.new, store: store, runs: Dev::Plan::GithubRuns.new(executor: actions.command_line),
      workflow_runs: Dev::Lifecycle::WorkflowRuns.new(gh: actions.gh, sleeper: ->(_seconds) { nil }), tick_locks: tick_locks(dir),
    )

    When
    accessor.build("1", dry: true, environment: {})

    Then "the stub's presence was asked of GitHub per repo; nothing was dispatched"
    notes(ui).include?("would dispatch demo#10 of demo#1")
    notes(ui).include?("⚠️ placeholder elsewhere#5  Far")
    actions.calls.include?(["api", "repos/#{REPO}/actions/workflows/dev-plan.yml"])
    actions.calls.include?(["api", "repos/d3mlabs/elsewhere/actions/workflows/dev-plan.yml"])
    actions.dispatched.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The accessor over the real dispatched executor and a fake GitHub
  # Actions: the executor built as the verb builds it, the wait's sleep
  # standing in for the world moving.
  def dispatched_plan_env(dir, store, actions, ui: RecordingUi.new, &on_sleep)
    project = Dir.mktmpdir("repo-", dir)
    FileUtils.mkdir_p(File.join(project, ".git"))
    issues = FakePlanIssues.new
    issues.define_singleton_method(:viewer_login) { "operator" }
    executor_factory = lambda do |_local, _jobs, err, _ui, _record|
      Dev::Plan::ActionsExecutor.new(
        workflow_runs: Dev::Lifecycle::WorkflowRuns.new(gh: actions.gh, sleeper: ->(_seconds) { nil }),
        runs: Dev::Plan::GithubRuns.new(executor: actions.command_line), err: err,
        sleeper: ->(_seconds) { on_sleep.call(actions) }, clock: -> { 0.0 },
      )
    end
    Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: Pathname(project), ui: ui, issues: issues, settings: FakePlanSettings.new,
      host_service: NoopHostService.new, store: store, executor_factory: executor_factory, build_records: build_records(dir),
      node_locks: node_locks(dir), tick_locks: tick_locks(dir), repository_locks: repository_locks(dir),
    )
  end

  # plans#104 end to end over GitHub Actions, faked: the driver dispatches
  # the stub per ready node, finds each run by name, watches the listing,
  # and the store shows each node's PR once its run ends green.
  test "the dispatched driver over the Actions executor dispatches each node to its repo's stub as it becomes ready and prints each run's link" do
    Given "a linear plan in this repo, GitHub running each dispatched node to a PR while the driver sleeps"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    actions = FakePlanActions.new(carrying: [REPO])
    store = linear_plan_store
    accessor = dispatched_plan_env(dir, store, actions, ui: ui) do |world|
      run = world.dispatched.find(&:in_flight?)
      next if run.nil?

      world.start(run)
      world.finish(run)
      number = Integer(run.inputs.fetch("node").split("#").last)
      pull_request = PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/#{number + 100}", head: "ai/#{number}-built")
      facts = { title: number == 10 ? "Base" : "Dependent", parent: "#{REPO}#1", pull_request: pull_request }
      facts[:blocked_by] = ["#{REPO}#10"] if number == 11
      store.add("#{REPO}##{number}", **facts)
    end

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", dispatched: true, watch: true, environment: {})

    Then "two runs, one per node, named by the scheme, the second's bases the first's PR head; the lines carry each run's page"
    actions.dispatched.map { |run| [run.name.split.first(2).join(" "), run.inputs.fetch("node"), run.inputs.fetch("bases"), run.inputs.fetch("runner")] } ==
      [["plan build-node", "#{REPO}#10", "", "ai-build"], ["plan build-node", "#{REPO}#11", "ai/10-built", "ai-build"]]
    actions.dispatched.all? { |run| run.inputs.fetch("requester") == "operator" && run.inputs.fetch("driver_run") == "" }
    notes(ui).include?("{{v}} dispatched demo#10 of demo#1 — #{actions.dispatched.fetch(0).inputs.fetch("id")} — #{actions.dispatched.fetch(0).url}")
    notes(ui).last == "tally — built: demo#10, demo#11"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "two drivers whose reaches share a node converge on its run: the second finds it dispatched and opens no second run" do
    Given "plan 1's driver dispatched node 10; plan 2's node waits on node 10"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    actions = FakePlanActions.new(carrying: [REPO])
    store = FakePlanStore.new
      .add("#{REPO}#1", title: "Plan", assignees: [OPERATOR])
      .add("#{REPO}#10", title: "Base", parent: "#{REPO}#1")
      .add("#{REPO}#2", title: "Other plan", assignees: [OPERATOR])
      .add("#{REPO}#20", title: "Dependent elsewhere", parent: "#{REPO}#2", blocked_by: ["#{REPO}#10"])
    first = dispatched_plan_env(dir, store, actions) { |_world| nil }
    second_ui = RecordingUi.new
    second = dispatched_plan_env(dir, store, actions, ui: second_ui) { |_world| nil }

    When "each driver makes its one pass, the second following its blocker into plan 1"
    first.build("1", environment: {})
    second.build("2", reach: true, environment: {})

    Then "one run of node 10, which the second driver reports as queued with the first's link"
    actions.dispatched.map { |run| run.inputs.fetch("node") } == ["#{REPO}#10"]
    notes(second_ui).include?("🕒 queued      demo#10  Base (demo#1) — #{actions.dispatched.fetch(0).url}")
    notes(second_ui).include?("⛔ blocked     demo#20  Dependent elsewhere")
    notes(second_ui).include?("                        ↳ blocked by demo#10 (queued)")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The head of plans#104 end to end, in one process tree: the driver over
  # the real in-process executor, each node a real `dev plan build-node`
  # subprocess (a fake `dev` standing in for the pass: it records how it
  # was run and leaves the node's mark), the store showing the mark on
  # the next read as GitHub would, the driver re-deriving until the tally.
  test "drive over the in-process executor runs build-node per node in this checkout, the dispatch on its environment, the second stacked on the first's PR" do
    Given "a linear plan in this repo, a fake `dev` that marks the node it built, and a store that shows the mark"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    project = Dir.mktmpdir("repo-", dir)
    system("git", "init", "-q", project, exception: true)
    system("git", "-C", project, "remote", "add", "origin", "git@github.com:#{REPO}.git", exception: true)
    marks = Pathname(dir) / "marks"
    FileUtils.mkdir_p(marks)
    fake_dev = Pathname(dir) / "dev"
    fake_dev.write(<<~SH)
      #!/bin/sh
      number="${DEV_PLAN_NODE##*#}"
      printf '%s\\n' "$*" > "#{marks}/argv.$number"
      pwd -P > "#{marks}/cwd.$number"
      env | grep '^DEV_PLAN_' | sort > "#{marks}/env.$number"
      echo "Building node $number"
      echo "bundle install in the worktree" >&2
      touch "#{marks}/$number"
    SH
    fake_dev.chmod(0o755)
    store = MarkedPlanStore.new(marks)
      .add("#{REPO}#1", title: "Plan", assignees: [OPERATOR])
      .add("#{REPO}#10", title: "Base", parent: "#{REPO}#1")
      .add("#{REPO}#11", title: "Dependent", parent: "#{REPO}#1", blocked_by: ["#{REPO}#10"])
    issues = FakePlanIssues.new
    issues.define_singleton_method(:viewer_login) { "operator" }
    executor_factory = lambda do |_local, jobs, _err, child_ui, record|
      Dev::Plan::InProcessExecutor.new(
        checkouts: Dev::Plan::Checkouts.new(project_root: Pathname(project), origin_repo: REPO, repository_locks: repository_locks(dir)), record: record,
        ui: child_ui, jobs: jobs, dev: [fake_dev.to_s], locks: node_locks(dir), poll_interval: 0.05,
      )
    end
    accessor = Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: Pathname(project), origin_repo: REPO),
      project_root: Pathname(project), ui: ui, issues: issues, settings: FakePlanSettings.new,
      host_service: NoopHostService.new, store: store, executor_factory: executor_factory,
      build_records: build_records(dir), node_locks: node_locks(dir), tick_locks: tick_locks(dir), repository_locks: repository_locks(dir), screen_factory: -> { nil },
    )

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", environment: {})

    Then "each node ran once as build-node in this checkout; the dependent stood on the base's PR head; both ended built; " \
         "the terminal is one frame: each pass nested under the driver's as a frame of its own, its lines one level deeper, " \
         "the driver's own lines at the driver's depth (dev#1152)"
    (marks / "argv.10").read == "plan build-node #{REPO}#1 #{REPO}#10\n"
    (marks / "argv.11").read == "plan build-node #{REPO}#1 #{REPO}#11\n"
    (marks / "cwd.11").read.chomp == File.realpath(project)
    env = (marks / "env.11").read.lines(chomp: true).to_h { |line| line.split("=", 2) }
    env.fetch("DEV_PLAN_PLAN") == "#{REPO}#1"
    env.fetch("DEV_PLAN_NODE") == "#{REPO}#11"
    env.fetch("DEV_PLAN_BASES") == "ai/10-built"
    env.fetch("DEV_PLAN_REQUESTER") == "operator"
    env.fetch("DEV_PLAN_DISPATCH_DRIVER") == "operator"
    env.fetch("DEV_PLAN_DISPATCH_ID").match?(/\A\d{8}T\d{6}Z-\h{4}\z/)
    notes(ui).include?("{{v}} dispatched demo#11 of demo#1 on ai/10-built — #{env.fetch("DEV_PLAN_DISPATCH_ID")}")
    notes(ui).last == "tally — built: demo#10, demo#11"
    # The driver left its record: its facts, its whole stream, one log per pass as the pipe delivered it (dev#1155).
    record = build_records(dir).all.fetch(0)
    build_records(dir).all.size == 1
    record.id == "20261223T100000Z-ab12"
    record.driver.ref == demo_ref(1)
    record.driver.pid == Process.pid
    record.driver.command == "dev plan build #{REPO}#1 --local"
    record.driver.checkout == Pathname(project)
    # Every pass says the run's findings first — the plan's three opaque nodes (plans#121).
    record.events.map { |event| event.fetch("event") } == [
      "check", "check", "check", "state", "state", "dispatch", "state",
      "check", "check", "check", "state", "state", "dispatch", "state",
      "check", "check", "check", "state", "state", "tally",
    ]
    # The dispatched node is said again right after its dispatch, as its run is (dev#1162).
    record.events.fetch(6).values_at("event", "ref", "state") == ["state", "#{REPO}#10", "running"]
    record.tally.fetch("built") == ["#{REPO}#10", "#{REPO}#11"]
    record.status == Dev::Plan::BuildRecord::Status::Finished
    record.log_path(10).read == "Building node 10\nbundle install in the worktree\n"
    record.log_path(11).read == "Building node 11\nbundle install in the worktree\n"
    # The local driver keeps its rework rule in the record (dev#1338): the checkout's cap, the driver's login its identity (dev#1298).
    record.driver.rework == Dev::Plan::ReworkRule.new(cap: 3, identity: "operator")
    ui.rows.fetch(0) == [:spin, "Reading who you are on GitHub", 0]
    ui.rows.fetch(1) == [:frame, "Building #{REPO}#1 (the subtree)", 0]
    ui.rows.select { |kind, _text, depth| kind == :frame && depth == 1 } == [[:frame, "demo#10  Base", 1], [:frame, "demo#11  Dependent", 1]]
    ui.rows.select { |kind, _text, _depth| kind == :echo } == [
      [:echo, "Building node 10", 2], [:echo, "bundle install in the worktree", 2],
      [:echo, "Building node 11", 2], [:echo, "bundle install in the worktree", 2],
    ]
    ui.rows.select { |kind, _text, _depth| kind == :note }.all? { |_kind, _text, depth| depth == 1 }
    ui.rows.index { |_kind, text, _depth| text == "demo#10  Base" } < ui.rows.index { |_kind, text, _depth| text == "Building node 10" }
    ui.rows.index { |_kind, text, _depth| text == "Building node 10" } < ui.rows.index { |_kind, text, _depth| text.start_with?("{{v}} dispatched demo#11") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the dispatched driver's record holds the NDJSON stream `build --json` tails, the driver's own lines on its log alone" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    out = StringIO.new
    ui = RecordingUi.new(out: out)
    accessor, _issues, executor = build_plan_env(dir, linear_plan_store, ui: ui)
    executor.finish(demo_ref(10), Dev::Plan::Run::Outcome::Failure)

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", dispatched: true, watch: true, environment: {})

    Then "every stream line is an event of the schema — each pass's check notices first, then states, dispatch, the dispatched node's state, tally"
    events = build_records(dir).record("20261223T100000Z-ab12").stream_path.readlines.map { |line| JSON.parse(line) }
    events.all? { |event| event.fetch("schema") == "dev-plan-build/1" }
    events.map { |event| event.fetch("event") } ==
      ["check", "check", "check", "state", "state", "dispatch", "state", "check", "check", "check", "state", "state", "tally"]
    events.fetch(0).values_at("level", "ref") == ["notice", "#{REPO}#1"]
    events.last.fetch("failed") == ["#{REPO}#10"]
    out.string.include?("Building #{REPO}#1 (the subtree)")
    !out.string.include?("dev-plan-build/1")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The tripwire of dev#1155: the driver's output is the log — every
  # event its row through the Ui's plain tier, one line per event the
  # record streamed, and not a byte of the board's. The driver's stdout
  # is its record's `driver.log` (dev#1161; dev#1213 for the dispatched
  # one), a file, so its Ui is the plain one either way; the expected
  # bytes are its rows replayed through a fresh one. What the watcher
  # prints of that log off a terminal is the next test's.
  test "the driver prints the log byte for byte as the event rows render: #{label}" do
    Given "a driver over a plain Ui on a sink, no terminal to be had"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    out = StringIO.new
    ui = RecordingUi.new(out: out)
    accessor, _issues, executor = build_plan_env(dir, linear_plan_store, ui: ui)
    executor.finish(demo_ref(10), Dev::Plan::Run::Outcome::Failure)

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", dispatched: !local, watch: true, environment: {})

    Then "the bytes are the rows through the plain tier; the rows are one per streamed event plus the frame; nothing the board would add"
    expected = plain_bytes(ui.rows)
    out.string == expected
    notes(ui).reject { |note| note.start_with?(" ") }.size == build_records(dir).all.fetch(0).events.size
    notes(ui).last == "tally — failed: demo#10"
    out.string.end_with?("tally — failed: demo#10\n")
    !out.string.include?("detached")
    !out.string.include?("❯")
    !out.string.include?("\e[")

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label              | local
    "the local driver" | true
    "dispatched"       | false
  end

  # The fake driver a `build --local` test starts in the real one's place
  # (dev#1161): another process, replaying a scenario's record.
  FAKE_DRIVER = File.expand_path("../../support/fake_plan_driver.rb", __dir__)
  # The dev command a mocked driver's argv begins with.
  DEV = ["dev"].freeze
  # The dispatch id a mocked driver's test starts its driver under, through the environment (as a sub-plan's is).
  DRIVER_ID = "20261223T100000Z-ab12"

  # A checkout for a driver's test: a repo whose origin is REPO.
  def checkout(dir)
    project = Dir.mktmpdir("repo-", dir)
    FileUtils.mkdir_p(File.join(project, ".git"))
    Pathname.new(project)
  end

  # The accessor of a `build --local`, `build --watch`, `open` or `stop`
  # test. With a `scenario`, the driver it starts is the fake replaying it
  # (dev#1161), started the way the real one is — as its own process, the
  # records root on its environment; with `drivers`, a stand-in for
  # `DriverProcess` the test asserts interactions on, the argv beginning
  # with DEV. Its executor factory is never reached under `--local`: the
  # driver is another process; without it the verb reads the ref's run
  # through `executor` before it starts the driver (dev#1213).
  def watcher_env(dir, scenario = nil, checkout: checkout(dir), ui: RecordingUi.new, screen: nil, executor: nil, settings: FakePlanSettings.new,
    drivers: Dev::Plan::DriverProcess, poll_interval: 0.0, sleeper: Dev::Plan::Accessor::DEFAULT_SLEEPER)
    factory = lambda do |_local, _jobs, _err, _ui, _record|
      executor || raise(NotImplementedError, "the watcher runs no executor: the driver does")
    end
    Dev::Plan::Accessor.new(
      workspace: StandingWorkspace.new(project_root: checkout, origin_repo: REPO),
      project_root: checkout, ui: ui, issues: FakePlanIssues.new, settings: settings,
      host_service: NoopHostService.new, store: linear_plan_store, executor_factory: factory,
      build_records: build_records(dir), screen_factory: -> { screen }, dev: scenario ? [RbConfig.ruby, FAKE_DRIVER, scenario.to_s] : DEV,
      poll_interval: poll_interval, sleeper: sleeper, drivers: drivers,
    )
  end

  # The argv the accessor starts a driver of plan 1 with, from DEV.
  def driver_argv(id, *flags)
    [*DEV, "plan", "drive", "#{REPO}#1", "--record", id, *flags]
  end

  # The environment a driver is started with: the scrubbed one, the builds root on it.
  def driver_env(dir)
    Dev::Plan::ChildDev::SCRUBBED_ENV.merge(Dev::Plan::BuildRecords::DIR_ENV => build_records(dir).root.to_s)
  end

  # A scenario's record landed under `id` in the builds root as a driver
  # of `pid` would write it — this process's by default, so the record
  # reads alive: what a mocked driver's watcher, board or stop finds.
  def land_record(dir, scenario, id: DRIVER_ID, pid: Process.pid, log: nil)
    target = build_records(dir).dir(id)
    FileUtils.mkdir_p(target.dirname)
    FileUtils.cp_r(scenario / "record", target)
    facts = JSON.parse((target / "driver.json").read).merge("pid" => pid)
    (target / "driver.json").write("#{JSON.pretty_generate(facts)}\n")
    (target / Dev::Plan::BuildRecord::DRIVER_LOG_FILE).write(log) if log
    build_records(dir).record(id)
  end

  # The tally a driver's stop path writes: demo#10's pass stopped — or
  # continuing on GitHub, a dispatched driver's — `built` counted beside it.
  def stop_tally(dispatched: false, built: [])
    states = { demo_ref(10) => Dev::Plan::State::Running }.merge(built.to_h { |ref| [ref, Dev::Plan::State::Built] })
    if dispatched
      Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: states, continuing: [demo_ref(10)])
    else
      Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: states, stopped: [demo_ref(10)])
    end
  end

  # A scenario for the fake driver: the record a real driver over the
  # fake executor wrote — demo#10 failing — and the tally a stop writes,
  # so the fake answers SIGINT as the real stop path does. `hold` keeps
  # the fake building after its events until stopped; `events` cuts the
  # stream to its first events, the tally with them; `tally: false` drops
  # the tally alone; `status` is how it exits; `pause` the seconds between
  # events. `dispatched` is a dispatched driver's record (dev#1213): the
  # tally a stop writes names the run as GitHub's, continuing. `built`
  # names the nodes the stop's tally counts as built beside the stopped one.
  def driver_scenario(dir, hold: false, events: nil, tally: true, status: 0, pause: 0, dispatched: false, built: [])
    template_dir = Dir.mktmpdir("template-", dir)
    accessor, _issues, executor = build_plan_env(template_dir, linear_plan_store)
    executor.finish(demo_ref(10), Dev::Plan::Run::Outcome::Failure)
    accessor.drive("1", record: "template", dispatched: dispatched, environment: {})
    scenario = Pathname(Dir.mktmpdir("scenario-", dir))
    FileUtils.cp_r(build_records(template_dir).record("template").dir, scenario / "record")
    stream = scenario / "record" / Dev::Plan::BuildRecord::STREAM_FILE
    lines = stream.readlines
    lines = lines.first(events) if events
    lines.pop unless tally
    stream.write(lines.join)
    land_runs(Dev::Plan::BuildRecord.open(scenario / "record"), lines)
    (scenario / "stopped.ndjson").write(stop_tally(dispatched: dispatched, built: built).json)
    FileUtils.touch(scenario / "hold") if hold
    (scenario / "status").write(status.to_s)
    (scenario / "pause").write(pause.to_s)
    scenario
  end

  # The run records the local executor leaves beside its stream (dev#1179),
  # one per pass the kept events dispatched, as the pass stands at the
  # stream's end: in flight while its last state is `running`, ended by
  # failure after. The board derives ⏳ and ❌ from these, not from the
  # stream (dev#1280), so a scenario without them shows every node ready.
  def land_runs(record, lines)
    events = lines.map { |line| JSON.parse(line) }
    events.select { |event| event.fetch("event") == "dispatch" }.each do |dispatch|
      last = events.reverse.find { |event| event.fetch("event") == "state" && event.fetch("ref") == dispatch.fetch("ref") }
      running = last&.fetch("state") == "running"
      record.write_run(Dev::Plan::BuildRecord::RunRecord.new(
        ref: Dev::Plan::IssueRef.parse(dispatch.fetch("ref"), default_repo: ""), dispatch_id: dispatch.fetch("id"),
        status: running ? Dev::Plan::Run::Status::InProgress : Dev::Plan::Run::Status::Completed,
        outcome: running ? nil : Dev::Plan::Run::Outcome::Failure, exit_status: running ? nil : 1, pid: running ? Process.pid : nil,
        dispatched_at: Time.now, ended_at: running ? nil : Time.now, worktree: nil, log: nil,
      ))
    end
  end

  # The scenario's events up to demo#10's `running` state: what a fake
  # driver left building by `q` holds at (dev#1227) — `q` with nothing in
  # flight stops the driver, so a detaching board needs a pass under way.
  IN_FLIGHT_EVENTS = 7

  # A screen that presses `q` once the board shows demo#10's pass in
  # flight, and so detaches rather than stops: the fake replays its
  # events one per `pause`, and a `q` on an earlier tick would find the
  # node ready and end the driver.
  def detaching_screen(size: [12, 80])
    FakeScreen.new(keys: [], size: size, then: lambda { |screen|
      screen.frames.last&.any? { |line| line.include?("⏳") } ? Dev::Plan::Key::Quit : nil
    })
  end

  # @return [String] the dispatch id the fake driver was started under
  def recorded_id(scenario)
    argv = (scenario / "argv").read.split
    argv.fetch(argv.index("--record") + 1)
  end

  # End a fake driver a test left building, as `dev plan stop` would, and reap it.
  def end_driver(record)
    Process.kill("INT", record.driver.pid)
    Process.wait(record.driver.pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end

  DETACHED_LINE = "{{i}} detached — the driver keeps building; `dev plan watch #{REPO}#1` re-attaches, `dev plan watch` lists this machine's builds.".freeze

  test "build --local starts the driver as a process of its own, leading its group, and sits at the board over its record; q with a pass in flight leaves it building, the one line naming `dev plan watch <ref>`" do
    Given "a fake driver that holds with its first pass in flight, and a screen that presses q once the board shows it"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    scenario = driver_scenario(dir, hold: true, events: IN_FLIGHT_EVENTS)
    screen = detaching_screen(size: [10, 120])
    accessor = watcher_env(dir, scenario, ui: ui, screen: screen)

    When
    accessor.build("1", local: true, environment: {})
    record = build_records(dir).record(recorded_id(scenario))

    Then "the driver is another process, its own group's leader, alive after q, started attended since the watcher has a screen (dev#1232); " \
         "its output is the record's log; the board was drawn over the record; the detach line is the watcher's one word"
    record.driver.pid != Process.pid
    (scenario / "pgid").read.chomp == record.driver.pid.to_s
    record.status == Dev::Plan::BuildRecord::Status::Running
    Dev::Plan::BuildRecords.id?(record.id)
    (scenario / "argv").read == "plan drive #{REPO}#1 --record #{record.id} --attended\n"
    (scenario / "env").read.lines.include?("DEV_PLAN_BUILDS_DIR=#{build_records(dir).root}\n")
    record.driver_log_path.read.start_with?("driver #{record.driver.pid}: building #{REPO}#1\n")
    screen.opened == 1
    !screen.open?
    screen.frames.fetch(0).fetch(0) == "running · #{record.id} · 3 findings (0 failures)"
    # The focused row is the plan's root (dev#1282), nothing holding it: `h`, not `r` (dev#1226); `f` while the driver runs (dev#1281).
    screen.last_frame.fetch(-1) == "↑↓ move · ⏎ fold · ← → fold · h hold · a assign · u release · p pause · f refresh · o open link · q detach"
    screen.last_frame.any? { |line| line.include?("demo#10  Base") }
    notes(ui) == [DETACHED_LINE]

    Cleanup
    end_driver(record)
    FileUtils.rm_rf(dir)
  end

  test "build --watch without --local starts the driver under --dispatched, once a driver of the ref is known not to run on GitHub, and sits at the board over its record (dev#1213)" do
    Given "a record of a driver with its first pass in flight, an executor that knows no run of the plan, and a screen that presses q once the board shows the pass"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    driver = typed_mock(Dev::Plan::DriverProcess)
    record = land_record(dir, driver_scenario(dir, events: IN_FLIGHT_EVENTS))
    screen = detaching_screen(size: [10, 120])
    executor = FakePlanExecutor.new
    checkout = checkout(dir)
    accessor = watcher_env(dir, checkout: checkout, ui: ui, screen: screen, executor: executor, drivers: drivers)

    When
    accessor.build("1", watch: true, environment: { "DEV_PLAN_DISPATCH_ID" => DRIVER_ID })

    Then "the verb read the ref's run and dispatched nothing — the driver does; the driver was started under --dispatched --watch from the checkout, " \
         "its record's dir and the builds root on its environment; the board was drawn; q detached, the driver building on"
    executor.asked == [[demo_ref(1)]]
    executor.dispatches.empty?
    ui.rows.include?([:spin, "Reading whether a driver of #{REPO}#1 is running", 0])
    1 * drivers.spawn(argv: driver_argv(DRIVER_ID, "--dispatched", "--watch"), env: driver_env(dir), dir: record.dir, chdir: checkout) >> driver
    _ * driver.exited? >> false
    record.status == Dev::Plan::BuildRecord::Status::Running
    screen.opened == 1
    screen.frames.fetch(0).fetch(0) == "running · #{DRIVER_ID} · 3 findings (0 failures)"
    notes(ui) == [DETACHED_LINE]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build --watch without --local refuses a driver of the ref already running on GitHub before any driver is started: no process, no record (dev#1213)" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    run = Dev::Plan::Run.new(status: Dev::Plan::Run::Status::InProgress, outcome: nil, url: "https://github.com/#{REPO}/actions/runs/9")
    executor = FakePlanExecutor.new.seed(demo_ref(1), run)
    accessor = watcher_env(dir, screen: FakeScreen.new(keys: [], size: [10, 120]), executor: executor, drivers: drivers)

    When
    error = assert_raises(Dev::Plan::Accessor::DriverRunningError) { accessor.build("1", watch: true, environment: {}) }

    Then
    error.message.start_with?("a driver of #{REPO}#1 is in progress on GitHub — #{run.url}")
    0 * drivers.spawn
    build_records(dir).all.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "stop on a dispatched driver interrupts it, looks for its tally every poll interval, and prints the tally it ends on, the runs left in flight named as GitHub's (dev#1213)" do
    Given "the record of a dispatched driver left building with its pass in flight, and a stop path that writes the tally while the stop sleeps"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    record = land_record(dir, driver_scenario(dir, events: IN_FLIGHT_EVENTS, dispatched: true))
    slept = []
    stop_path = lambda do |seconds|
      slept << seconds
      record.append(stop_tally(dispatched: true))
    end
    accessor = watcher_env(dir, ui: ui, drivers: drivers, poll_interval: 0.25, sleeper: stop_path)

    When
    accessor.stop("1")

    Then "the driver was interrupted by its pid; one wait of the interval before the tally was there"
    1 * drivers.interrupt(Process.pid)
    slept == [0.25]
    record.status == Dev::Plan::BuildRecord::Status::Finished
    record.tally.fetch("continuing") == ["#{REPO}#10"]
    record.driver.command == "dev plan build #{REPO}#1 --watch"
    notes(ui) == ["tally — continuing on GitHub: demo#10"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a watcher whose driver finishes leaves the board on that tick, the whole record drawn, prints the tally and returns" do
    Given "the record of a driver that ran to its tally, the driver gone, and a screen nobody presses a key on"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    driver = typed_mock(Dev::Plan::DriverProcess)
    record = land_record(dir, driver_scenario(dir))
    screen = FakeScreen.new(keys: [], size: [10, 100])
    accessor = watcher_env(dir, ui: ui, screen: screen, drivers: drivers)

    When
    accessor.build("1", local: true, environment: { "DEV_PLAN_DISPATCH_ID" => DRIVER_ID })

    Then
    1 * drivers.spawn(argv: driver_argv(DRIVER_ID, "--attended"), env: driver_env(dir), dir: record.dir, chdir: anything) >> driver
    _ * driver.exited? >> true
    1 * driver.wait >> exit_status(0)
    record.status == Dev::Plan::BuildRecord::Status::Finished
    screen.opened == 1
    !screen.open?
    screen.last_frame.fetch(0) == "finished · #{DRIVER_ID} · 3 findings (0 failures)"
    screen.last_frame.fetch(-2) == "tally — failed: demo#10"
    notes(ui) == ["tally — failed: demo#10"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build --local off a terminal starts the driver the same way and tails its log to stdout, byte for byte, until it ends" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    out = StringIO.new
    err = StringIO.new
    ui = RecordingUi.new
    scenario = driver_scenario(dir)
    accessor = watcher_env(dir, scenario, ui: ui)

    When
    accessor.build("1", local: true, out: out, err: err, environment: {})
    record = build_records(dir).record(recorded_id(scenario))

    Then "stdout is the log, the driver's stderr line included; nothing on err or through the Ui; no board's byte"
    out.string == record.driver_log_path.read
    out.string.lines.first == "driver #{record.driver.pid}: building #{REPO}#1\n"
    out.string.lines.last == "tally\n"
    out.string.lines.size == record.events.size + 1
    err.string == ""
    ui.rows == []
    !out.string.include?("\e[")
    (scenario / "argv").read == "plan drive #{REPO}#1 --record #{record.id}\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build --local --json tails the driver's stream to stdout and its log to stderr, byte for byte; --json or --dry on a terminal never opens the board, the flags the driver's" do
    Given "the record and log of a driver that ran to its tally, the driver gone, and a screen that would press q"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    out = StringIO.new
    err = StringIO.new
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    driver = typed_mock(Dev::Plan::DriverProcess)
    screen = FakeScreen.new(keys: [Dev::Plan::Key::Quit])
    record = land_record(dir, driver_scenario(dir), log: "driver 4242: building #{REPO}#1\ntally\n")
    dry_id = "20261223T100000Z-ab13"
    json_accessor = watcher_env(dir, screen: screen, drivers: drivers)
    dry_accessor = watcher_env(dir, screen: screen, drivers: drivers)

    When
    json_accessor.build("1", local: true, json: true, out: out, err: err, environment: { "DEV_PLAN_DISPATCH_ID" => DRIVER_ID })
    dry_accessor.build("1", local: true, dry: true, reach: true, jobs: 3, watch: true, model: "acme-mini", environment: { "DEV_PLAN_DISPATCH_ID" => dry_id })

    Then
    1 * drivers.spawn(argv: driver_argv(DRIVER_ID), env: driver_env(dir), dir: record.dir, chdir: anything) >> driver
    1 * drivers.spawn(
      argv: driver_argv(dry_id, "--reach", "--dry", "--jobs", "3", "--watch", "--model", "acme-mini"), env: driver_env(dir), dir: build_records(dir).dir(dry_id), chdir: anything,
    ) >> driver
    _ * driver.exited? >> true
    _ * driver.log_path >> record.driver_log_path
    2 * driver.wait >> exit_status(0)
    screen.opened == 0
    out.string == record.stream_path.read
    out.string.lines.map { |line| JSON.parse(line).fetch("event") }.last == "tally"
    err.string == "driver 4242: building #{REPO}#1\ntally\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a driver that ends before it derives — a check failure, a refusal — never had a board: its log is printed and its end is the typed error naming the log" do
    Given "the record of a driver that wrote the check findings and exited 1, its log, and a terminal"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    out = StringIO.new
    ui = RecordingUi.new
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    driver = typed_mock(Dev::Plan::DriverProcess)
    log = "driver 4242: building #{REPO}#1\ncheck #{REPO}#1\ncheck #{REPO}#10\ncheck #{REPO}#11\n"
    record = land_record(dir, driver_scenario(dir, events: 3, status: 1), log: log)
    screen = FakeScreen.new(keys: [Dev::Plan::Key::Quit])
    accessor = watcher_env(dir, ui: ui, screen: screen, drivers: drivers)

    When
    error = assert_raises(Dev::Plan::Accessor::DriverFailedError) do
      accessor.build("1", local: true, out: out, environment: { "DEV_PLAN_DISPATCH_ID" => DRIVER_ID })
    end

    Then
    1 * drivers.spawn(argv: driver_argv(DRIVER_ID, "--attended"), env: driver_env(dir), dir: record.dir, chdir: anything) >> driver
    _ * driver.exited? >> true
    _ * driver.log_path >> record.driver_log_path
    1 * driver.wait >> exit_status(1)
    screen.opened == 0
    error.message == "the driver of #{REPO}#1 ended with status 1 — its log: #{record.driver_log_path}"
    out.string == log
    ui.rows == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a driver that dies under the board closes it before the error surfaces, the screen given back, no tally said" do
    Given "a fake driver that exits 1 after its events, without a tally"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    scenario = driver_scenario(dir, tally: false, status: 1)
    screen = FakeScreen.new(keys: [], size: [10, 100])
    accessor = watcher_env(dir, scenario, ui: ui, screen: screen)

    When
    error = assert_raises(Dev::Plan::Accessor::DriverFailedError) { accessor.build("1", local: true, environment: {}) }
    record = build_records(dir).record(recorded_id(scenario))

    Then
    screen.opened == 1
    !screen.open?
    error.message == "the driver of #{REPO}#1 ended with status 1 — its log: #{record.driver_log_path}"
    record.status == Dev::Plan::BuildRecord::Status::Abandoned
    ui.rows == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a sub-plan's driver is started under the id it was dispatched by — the argv's --record, the record's dir — where the parent's board finds its record" do
    Given "a watcher off a terminal, started the way the in-process executor starts a sub-plan's driver: DEV_PLAN_DISPATCH_ID on its environment"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    driver = typed_mock(Dev::Plan::DriverProcess)
    checkout = checkout(dir)
    accessor = watcher_env(dir, checkout: checkout, drivers: drivers)

    When
    accessor.build("1", local: true, out: StringIO.new, environment: { "DEV_PLAN_DISPATCH_ID" => DRIVER_ID, "DEV_PLAN_REQUESTER" => "operator" })

    Then
    1 * drivers.spawn(argv: driver_argv(DRIVER_ID), env: driver_env(dir), dir: build_records(dir).dir(DRIVER_ID), chdir: checkout) >> driver
    _ * driver.exited? >> true
    _ * driver.log_path >> build_records(dir).dir(DRIVER_ID) / Dev::Plan::BuildRecord::DRIVER_LOG_FILE
    1 * driver.wait >> exit_status(0)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "Ctrl-C at the watcher is forwarded to the driver's group: the driver's stop path writes the tally with the pass in flight stopped, the watcher prints it and returns; the handler is given back" do
    Given "a fake driver that holds after its first pass, and a screen whose first tick is the interrupt"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    scenario = driver_scenario(dir, hold: true)
    interrupted = false
    interrupt_once = lambda do |_screen|
      unless interrupted
        interrupted = true
        Process.kill("INT", Process.pid)
      end
      nil
    end
    screen = FakeScreen.new(keys: [], size: [10, 100], then: interrupt_once)
    accessor = watcher_env(dir, scenario, ui: ui, screen: screen)

    When
    accessor.build("1", local: true, environment: {})
    record = build_records(dir).record(recorded_id(scenario))

    Then
    record.status == Dev::Plan::BuildRecord::Status::Finished
    record.tally.fetch("stopped") == ["#{REPO}#10"]
    notes(ui) == ["tally — stopped: demo#10"]
    screen.last_frame.fetch(-2) == "tally — stopped: demo#10"
    !screen.open?
    record.driver_log_path.read.end_with?("stopped\n")
    Signal.trap("INT", "DEFAULT") == "DEFAULT"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "stop <ref> | <id> sends a detached driver the stop its watcher's Ctrl-C is, waits for its tally and prints it" do
    Given "two drivers left building by q with a pass in flight, one to stop by id, one by ref"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    by_id = driver_scenario(dir, hold: true, events: IN_FLIGHT_EVENTS)
    by_ref = driver_scenario(dir, hold: true, events: IN_FLIGHT_EVENTS)
    # Both replay one template's started_at, so the ids order them: the second is the ref's newest.
    watcher_env(dir, by_id, screen: detaching_screen)
      .build("1", local: true, environment: { "DEV_PLAN_DISPATCH_ID" => "20261223T100000Z-0001" })
    watcher_env(dir, by_ref, screen: detaching_screen)
      .build("1", local: true, environment: { "DEV_PLAN_DISPATCH_ID" => "20261223T110000Z-0002" })
    first = build_records(dir).record(recorded_id(by_id))
    second = build_records(dir).record(recorded_id(by_ref))
    accessor = watcher_env(dir, by_ref, ui: ui)

    When
    accessor.stop(first.id)
    accessor.stop("1")

    Then
    [first, second].map(&:status).uniq == [Dev::Plan::BuildRecord::Status::Finished]
    first.tally.fetch("stopped") == ["#{REPO}#10"]
    ui.rows == [
      [:frame, "Stopping #{REPO}#1", 0],
      [:spin, "Stopping driver #{first.driver.pid} (#{first.id}) and waiting for its tally", 1],
      [:note, "tally — stopped: demo#10", 1],
      [:frame, "Stopping #{REPO}#1", 0],
      [:spin, "Stopping driver #{second.driver.pid} (#{second.id}) and waiting for its tally", 1],
      [:note, "tally — stopped: demo#10", 1],
    ]

    Cleanup
    [first, second].each { |record| end_driver(record) }
    FileUtils.rm_rf(dir)
  end

  test "stop on a build whose driver is not running says so: #{label}" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, _issues, _executor = build_plan_env(dir, linear_plan_store, ui: ui)
    dead_pid = spawn("true").tap { |pid| Process.wait(pid) }
    record = build_records(dir).create(id: "20261223T100000Z-0001", driver: driver_facts(started_at: Time.utc(2026, 12, 23, 14), pid: dead_pid))
    record.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: { demo_ref(10) => Dev::Plan::State::Built })) if tallied

    When
    error = assert_raises(Dev::Plan::Accessor::DriverNotRunningError) { accessor.stop(ref) }
    missing = assert_raises(Dev::Plan::Accessor::NoBuildError) { accessor.stop("2") }

    Then
    error.message == "no driver of #{REPO}#1 is running — build 20261223T100000Z-0001 is #{status}"
    missing.message == "no local build of 2 on this machine — `dev plan watch` lists them"
    ui.rows == []

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                | ref                     | tallied | status
    "finished, by ref"   | "1"                     | true    | "finished"
    "abandoned, by id"   | "20261223T100000Z-0001" | false   | "abandoned"
  end

  test "stop on a driver that dies without a tally says so, naming its log" do
    Given "the record of a driver with a pass in flight, whose process dies while the stop waits for a tally it never writes"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    dying = spawn("sleep", "30")
    record = land_record(dir, driver_scenario(dir, events: IN_FLIGHT_EVENTS), pid: dying)
    slept = []
    death = lambda do |seconds|
      slept << seconds
      Process.kill("KILL", dying)
      Process.wait(dying)
    end
    accessor = watcher_env(dir, ui: ui, drivers: drivers, poll_interval: 0.25, sleeper: death)

    When
    error = assert_raises(Dev::Plan::Accessor::DriverNotRunningError) { accessor.stop(record.id) }

    Then "the driver was interrupted; one wait of the interval, then the look found it gone"
    1 * drivers.interrupt(dying)
    slept == [0.25]
    error.message == "the driver of #{REPO}#1 ended without a tally — its log: #{record.driver_log_path}"
    record.status == Dev::Plan::BuildRecord::Status::Abandoned

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # Every file of the record dated `at`: a record whose last write was then.
  def age_record(record, at:)
    File.utime(at, at, *record.dir.children.map(&:to_s), record.dir.to_s)
  end

  test "watch with no argument lists this machine's builds newest first — running and abandoned with their passes as the run records stand, " \
       "finished with its counts, abandoned with its last event — each with its age and, past the TTL, that the next build removes it (dev#1196); " \
       "a running build under its flag as `paused` (dev#1225); and says where they are when there are none" do
    Given "six records: one of this process without a tally and no pass yet, paused; one running with passes recorded, one finished, one of a pid nothing has, " \
          "and two last written eight days ago — a finished one, and a running one"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, _issues, _executor = build_plan_env(dir, linear_plan_store, ui: ui)
    records = build_records(dir)
    dead_pid = spawn("true").tap { |pid| Process.wait(pid) }
    running = records.create(id: "20261223T120000Z-0004", driver: driver_facts(started_at: Time.utc(2026, 12, 23, 17)))
    running.pause
    passing = other_build(
      dir, id: "20261223T110000Z-0003", driver_ref: demo_ref(1), started_at: Time.utc(2026, 12, 23, 16),
      runs: [["demo#10", Dev::Plan::Run::Outcome::Failure], ["demo#11", nil], ["demo#12", nil], ["demo#13", Dev::Plan::Run::Outcome::Success]],
    )
    finished = records.create(id: "20261223T100000Z-0002", driver: driver_facts(started_at: Time.utc(2026, 12, 23, 15)))
    finished.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: { demo_ref(10) => Dev::Plan::State::Built, demo_ref(11) => Dev::Plan::State::Failed }))
    abandoned = other_build(
      dir, id: "20261223T090000Z-0001", driver_ref: demo_ref(1), pid: dead_pid, started_at: Time.utc(2026, 12, 23, 14),
      runs: [["demo#10", Dev::Plan::Run::Outcome::Failure], ["demo#11", nil]],
    )
    stale = records.create(id: "20261215T100000Z-0000", driver: driver_facts(started_at: Time.utc(2026, 12, 15, 15)))
    stale.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: { demo_ref(10) => Dev::Plan::State::Built }))
    age_record(stale, at: Time.now - 8 * 86_400)
    old_running = records.create(id: "20261214T100000Z-0009", driver: driver_facts(started_at: Time.utc(2026, 12, 14, 15)))
    age_record(old_running, at: Time.now - 8 * 86_400)
    empty_ui = RecordingUi.new
    empty, _issues, _executor = build_plan_env(Dir.mktmpdir("empty-", dir), linear_plan_store, ui: empty_ui)

    When
    accessor.watch
    empty.watch

    Then "a running build's passes in the order dispatched; an abandoned build's unended pass is abandoned too; a build with no pass recorded says only its status — " \
         "`paused` for the flagged one; the age is since the last write, and only the finished one past the TTL is marked"
    ui.rows.fetch(0) == [:frame, "Builds on this machine", 0]
    notes(ui) == [
      "#{REPO}#1  #{running.driver.started_at.localtime.strftime("%Y-%m-%d %H:%M")}  paused  — 20261223T120000Z-0004  0m ago",
      "#{REPO}#1  #{passing.driver.started_at.localtime.strftime("%Y-%m-%d %H:%M")}  running (failed 1 · running 2 · succeeded 1)  — 20261223T110000Z-0003  0m ago",
      "#{REPO}#1  #{finished.driver.started_at.localtime.strftime("%Y-%m-%d %H:%M")}  finished (built 1 · failed 1)  — 20261223T100000Z-0002  0m ago",
      "#{REPO}#1  #{abandoned.driver.started_at.localtime.strftime("%Y-%m-%d %H:%M")}  abandoned (last event " \
        "#{abandoned.last_event_at.localtime.strftime("%Y-%m-%d %H:%M")} · failed 1 · abandoned 1)  — 20261223T090000Z-0001  0m ago",
      "#{REPO}#1  #{stale.driver.started_at.localtime.strftime("%Y-%m-%d %H:%M")}  finished (built 1)  — 20261215T100000Z-0000  8d ago — next build removes it",
      "#{REPO}#1  #{old_running.driver.started_at.localtime.strftime("%Y-%m-%d %H:%M")}  running  — 20261214T100000Z-0009  8d ago",
    ]
    notes(empty_ui).fetch(0).start_with?("no builds under ")
    notes(empty_ui).fetch(0).end_with?("/plan-builds — `dev plan build <ref> --local` or `--watch` leaves one")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "watch <ref> opens the board of the ref's newest build, watch <id> that build's; no such build, or no terminal, is the typed refusal" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    screen = FakeScreen.new(keys: [Dev::Plan::Key::Quit], size: [10, 100])
    accessor, _issues, _executor = build_plan_env(dir, linear_plan_store, ui: ui, screen: screen)
    blind, _issues, _executor = build_plan_env(dir, linear_plan_store, ui: RecordingUi.new)
    records = build_records(dir)
    older = records.create(id: "20261223T090000Z-0001", driver: driver_facts(started_at: Time.utc(2026, 12, 23, 14)))
    older.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: { demo_ref(10) => Dev::Plan::State::Built }))
    newest = records.create(id: "20261223T110000Z-0002", driver: driver_facts(started_at: Time.utc(2026, 12, 23, 16)))
    newest.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: { demo_ref(10) => Dev::Plan::State::Failed }))

    When
    accessor.watch("1")
    by_ref = screen.last_frame
    screen.instance_variable_get(:@keys) << Dev::Plan::Key::Quit
    accessor.watch("20261223T090000Z-0001")
    by_id = screen.last_frame
    missing = begin
      accessor.watch("2")
    rescue Dev::Plan::Accessor::NoBuildError => e
      e
    end
    missing_id = begin
      accessor.watch("20261223T000000Z-ffff")
    rescue Dev::Plan::Accessor::NoBuildError => e
      e
    end
    no_terminal = begin
      blind.watch("1")
    rescue Dev::Plan::Accessor::NoTerminalError => e
      e
    end

    Then
    by_ref.fetch(0) == "finished · 20261223T110000Z-0002"
    by_ref.fetch(-2) == "tally — failed: demo#10"
    by_id.fetch(0) == "finished · 20261223T090000Z-0001"
    by_id.fetch(-2) == "tally — built: demo#10"
    screen.opened == 2
    !screen.open?
    ui.rows == []
    missing.message == "no local build of 2 on this machine — `dev plan watch` lists them"
    missing_id.message.start_with?("no local build of 20261223T000000Z-ffff")
    no_terminal.message == "`dev plan watch 1` draws a board: it needs a terminal"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "open --local starts a local driver of the ref paused and sits at the board over it; q with nothing in flight ends the driver as stop would, its tally printed (dev#1227)" do
    Given "a driver that writes its record — its first pass derived, nothing dispatched — as the watcher first waits for it, a screen that presses q on its second tick, " \
          "and a stop path that writes the tally on the tick after"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    driver = typed_mock(Dev::Plan::DriverProcess)
    scenario = driver_scenario(dir, events: 5)
    derivation = ->(_seconds) { land_record(dir, scenario) unless build_records(dir).record(DRIVER_ID) }
    stop_path = lambda do |_screen|
      build_records(dir).record(DRIVER_ID).append(stop_tally)
      nil
    end
    screen = FakeScreen.new(keys: [nil, Dev::Plan::Key::Quit, stop_path], size: [10, 120])
    checkout = checkout(dir)
    accessor = watcher_env(dir, checkout: checkout, ui: ui, screen: screen, drivers: drivers, sleeper: derivation)

    When
    accessor.open("1", local: true, environment: { "DEV_PLAN_DISPATCH_ID" => DRIVER_ID })
    record = build_records(dir).record(DRIVER_ID)

    Then "the driver was started paused and attended, as `build --local` starts one otherwise; q interrupted it, the board held for the tally, the tally the one line"
    1 * drivers.spawn(argv: driver_argv(DRIVER_ID, "--watch", "--paused", "--attended"), env: driver_env(dir), dir: build_records(dir).dir(DRIVER_ID), chdir: checkout) >> driver
    _ * driver.exited? >> false
    1 * drivers.interrupt(Process.pid)
    1 * driver.wait >> exit_status(0)
    record.status == Dev::Plan::BuildRecord::Status::Finished
    record.tally.fetch("stopped") == ["#{REPO}#10"]
    screen.opened == 1
    !screen.open?
    screen.frames.fetch(0).fetch(0) == "running · #{DRIVER_ID} · 3 findings (0 failures)"
    # The footer from q to the tally: what the key did, until the board is given back.
    screen.last_frame.fetch(-2) == "stopping the driver — nothing in flight; its tally follows"
    notes(ui) == ["tally — stopped: demo#10"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "open --reach --local carries both flags to the driver, and a ref typed as a bare number is this repo's" do
    Given "a driver that writes its record — its first pass in flight — as the watcher first waits for it, and a screen that presses q once the board shows it"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    driver = typed_mock(Dev::Plan::DriverProcess)
    scenario = driver_scenario(dir, events: IN_FLIGHT_EVENTS)
    derivation = ->(_seconds) { land_record(dir, scenario) unless build_records(dir).record(DRIVER_ID) }
    accessor = watcher_env(dir, screen: detaching_screen(size: [10, 120]), drivers: drivers, sleeper: derivation)

    When
    accessor.open("#1", reach: true, local: true, environment: { "DEV_PLAN_DISPATCH_ID" => DRIVER_ID })

    Then
    1 * drivers.spawn(
      argv: driver_argv(DRIVER_ID, "--reach", "--watch", "--paused", "--attended"), env: driver_env(dir), dir: build_records(dir).dir(DRIVER_ID), chdir: anything,
    ) >> driver
    _ * driver.exited? >> false

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "open without --local starts the driver under --dispatched, as build --watch does, paused and not attended, once a driver of the ref is known not to run on GitHub (dev#1238)" do
    Given "a dispatched driver that writes its record — its first pass in flight — as the watcher first waits for it, an executor that knows no run of the ref, " \
          "and a screen that presses q once the board shows the pass"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    driver = typed_mock(Dev::Plan::DriverProcess)
    scenario = driver_scenario(dir, events: IN_FLIGHT_EVENTS, dispatched: true)
    derivation = ->(_seconds) { land_record(dir, scenario) unless build_records(dir).record(DRIVER_ID) }
    executor = FakePlanExecutor.new
    screen = detaching_screen(size: [10, 120])
    accessor = watcher_env(dir, ui: ui, screen: screen, executor: executor, drivers: drivers, sleeper: derivation)

    When
    accessor.open("1", environment: { "DEV_PLAN_DISPATCH_ID" => DRIVER_ID })
    record = build_records(dir).record(DRIVER_ID)

    Then "the verb read the ref's run and dispatched nothing — the driver does; the argv is build --watch's plus --paused, --attended absent; the board was drawn; q detached"
    executor.asked == [[demo_ref(1)]]
    executor.dispatches.empty?
    ui.rows.include?([:spin, "Reading whether a driver of #{REPO}#1 is running", 0])
    1 * drivers.spawn(argv: driver_argv(DRIVER_ID, "--dispatched", "--watch", "--paused"), env: driver_env(dir), dir: build_records(dir).dir(DRIVER_ID), chdir: anything) >> driver
    _ * driver.exited? >> false
    record.status == Dev::Plan::BuildRecord::Status::Running
    screen.opened == 1
    notes(ui) == [DETACHED_LINE]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "open without --local refuses #{refusal} before any driver is started: no process, no record (dev#1238)" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    run_url = "https://github.com/#{REPO}/actions/runs/9"
    executor = FakePlanExecutor.new
    executor.seed(demo_ref(1), Dev::Plan::Run.new(status: Dev::Plan::Run::Status::InProgress, outcome: nil, url: run_url)) if running
    accessor = watcher_env(
      dir, screen: FakeScreen.new(keys: [], size: [10, 120]), executor: executor, settings: FakePlanSettings.new(pools: pools), drivers: drivers,
    )

    When
    error = assert_raises(error_class) { accessor.open("1", environment: {}) }

    Then
    error.message.start_with?(message % run_url)
    0 * drivers.spawn
    build_records(dir).all.empty?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    refusal                                 | pools | running | error_class                             | message
    "when no pool is configured"            | false | false   | Dev::Settings::MissingSettingError      | "no runner label configured for `plan.runner`"
    "a driver of the ref running on GitHub" | true  | true    | Dev::Plan::Accessor::DriverRunningError | "a driver of #{REPO}#1 is in progress on GitHub — %s"
  end

  test "open off a terminal refuses before anything starts, naming the printing verb: no driver, no record, nothing said" do
    Given "an accessor with no screen"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    accessor = watcher_env(dir, ui: ui, drivers: drivers)

    When
    error = assert_raises(Dev::Plan::Accessor::NoTerminalError) { accessor.open("1", environment: {}) }

    Then
    error.message == "dev plan open needs a terminal — dev plan graph 1 prints the plan"
    0 * drivers.spawn
    build_records(dir).all.empty?
    ui.rows == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "open on a ref whose driver already runs on this machine re-attaches to that driver's board, as watch <ref> does, and starts no second driver" do
    Given "the record of a driver of the ref building with a pass in flight, and a screen that presses q once the board shows it"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    running = land_record(dir, driver_scenario(dir, events: IN_FLIGHT_EVENTS))
    screen = detaching_screen(size: [10, 120])
    accessor = watcher_env(dir, ui: ui, screen: screen, drivers: drivers)

    When
    accessor.open("1", local: true, environment: {})

    Then "the open drew the running driver's board and started nothing"
    0 * drivers.spawn
    build_records(dir).all.map(&:id) == [running.id]
    screen.opened == 1
    screen.frames.fetch(0).fetch(0) == "running · #{running.id} · 3 findings (0 failures)"
    running.status == Dev::Plan::BuildRecord::Status::Running
    notes(ui) == [DETACHED_LINE]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "build --local's board follows the same q rule: with nothing in flight, q ends the driver and prints its tally (dev#1227); " \
       "`dev plan watch` then lists the build as finished with the tally's counts (dev#1232)" do
    Given "the record of a driver with its first pass derived and nothing dispatched, a screen that presses q on its second tick, and a stop path whose tally counts a built node"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    drivers = typed_mock(Dev::Plan::DriverProcess, class_of: true)
    driver = typed_mock(Dev::Plan::DriverProcess)
    record = land_record(dir, driver_scenario(dir, events: 5))
    stop_path = lambda do |_screen|
      record.append(stop_tally(built: [demo_ref(11)]))
      nil
    end
    screen = FakeScreen.new(keys: [nil, Dev::Plan::Key::Quit, stop_path], size: [10, 120])
    accessor = watcher_env(dir, ui: ui, screen: screen, drivers: drivers)

    When
    accessor.build("1", local: true, environment: { "DEV_PLAN_DISPATCH_ID" => DRIVER_ID })
    accessor.watch

    Then
    1 * drivers.spawn(argv: driver_argv(DRIVER_ID, "--attended"), env: driver_env(dir), dir: record.dir, chdir: anything) >> driver
    _ * driver.exited? >> false
    1 * drivers.interrupt(Process.pid)
    1 * driver.wait >> exit_status(0)
    record.status == Dev::Plan::BuildRecord::Status::Finished
    notes(ui) == [
      "tally — built: demo#11 · stopped: demo#10",
      "#{REPO}#1  #{record.driver.started_at.localtime.strftime("%Y-%m-%d %H:%M")}  finished (built 1)  — #{DRIVER_ID}  0m ago",
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "drive --paused keeps the ref's marks — a held plan opens held — and records the opener as its command (dev#1227)" do
    Given "a held plan whose base is in flight from another driver; the flag lifts as that pass ends, so the loop ends"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, issues, executor = build_plan_env(dir, linear_plan_store(plan_labels: ["held"]), ui: ui)
    issues.seed_label(demo_ref(1), "held")
    records = build_records(dir)
    executor
      .seed(demo_ref(10), Dev::Plan::Run.new(status: Dev::Plan::Run::Status::InProgress, outcome: nil, url: "local:20261223T090000Z-0000"))
      .finish(demo_ref(10), Dev::Plan::Run::Outcome::Failure) { records.record("20261223T100000Z-ab12").unpause }

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", watch: true, environment: {}, paused: true)
    record = records.record("20261223T100000Z-ab12")

    Then "the hold stands on the plan, nothing lifted it, the dependent derives held by its plan; the record says what verb it ran for"
    issues.labels(demo_ref(1)) == ["held"]
    ui.rows.none? { |_kind, text, _depth| text.start_with?("Lifting the hold") }
    notes(ui).none? { |text| text.include?("lifted the hold") }
    notes(ui).include?("⏸️ held        demo#11  Dependent")
    executor.dispatches.empty?
    record.driver.command == "dev plan open #{REPO}#1 --local"
    record.status == Dev::Plan::BuildRecord::Status::Finished

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "drive --paused goes on past a check failure: the finding on the stream for the board, the failure said once, nothing refused (dev#1227)" do
    Given "a failing plan whose base is in flight from another driver; the flag lifts as that pass ends, so the loop ends"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    failing = linear_plan_store.add("#{REPO}#1", title: "Plan", body: STAGED_PLAN_BODY, assignees: [OPERATOR])
    accessor, _issues, executor = build_plan_env(dir, failing, ui: ui)
    records = build_records(dir)
    executor
      .seed(demo_ref(10), Dev::Plan::Run.new(status: Dev::Plan::Run::Status::InProgress, outcome: nil, url: "local:20261223T090000Z-0000"))
      .finish(demo_ref(10), Dev::Plan::Run::Outcome::Failure) { records.record("20261223T100000Z-ab12").unpause }

    When
    accessor.drive("1", record: "20261223T100000Z-ab12", watch: true, environment: {}, paused: true)
    record = records.record("20261223T100000Z-ab12")

    Then
    notes(ui).any? { |text| text.start_with?("{{x}} failure: demo#1 a staged `## Subtasks` section") }
    notes(ui).include?("{{x}} #{REPO}#1: 1 check failure — the plan does not build until fixed; the board refuses `b` while a failure stands")
    record.events.map { |event| event.fetch("event") }.first(6) == ["check", "check", "check", "check", "pause", "state"]
    record.status == Dev::Plan::BuildRecord::Status::Finished
    executor.dispatches.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The record root and the screen are this machine's: their defaults go
  # through the host-probe guard, named for injection, and lifted they
  # read the machine — the builds dir off its environment, the screen off
  # the process's own streams (a pipe here: stdin is reopened on the null
  # device for the test's duration, so the default answers no terminal
  # wherever the suite runs).
  test "the accessor's record root, locks dirs and screen defaults are probed by name; lifted, the root follows DEV_PLAN_BUILDS_DIR, " \
       "the locks XDG_STATE_HOME, and a pipe is no terminal" do
    Given "an accessor with nothing injected, one with the records injected but not the locks nor the screen, one with the node locks but not the tick locks, " \
          "and one with both but not the repository locks"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    project = Dir.mktmpdir("repo-", dir)
    system("git", "init", "-q", project, exception: true)
    system("git", "-C", project, "remote", "add", "origin", "git@github.com:#{REPO}.git", exception: true)
    issues = FakePlanIssues.new
    issues.define_singleton_method(:viewer_login) { "operator" }
    defaults = Dev::Plan::Accessor.new(
      project_root: Pathname.new(project), ui: ui, issues: issues, settings: FakePlanSettings.new, host_service: NoopHostService.new,
      store: linear_plan_store, executor_factory: ->(_local, _jobs, _err, _ui, _record) { FakePlanExecutor.new },
    )
    blind = Dev::Plan::Accessor.new(
      project_root: Pathname.new(project), ui: ui, issues: issues, settings: FakePlanSettings.new, host_service: NoopHostService.new,
      store: linear_plan_store, executor_factory: ->(_local, _jobs, _err, _ui, _record) { FakePlanExecutor.new },
      build_records: build_records(dir),
    )
    half_blind = Dev::Plan::Accessor.new(
      project_root: Pathname.new(project), ui: ui, issues: issues, settings: FakePlanSettings.new, host_service: NoopHostService.new,
      store: linear_plan_store, executor_factory: ->(_local, _jobs, _err, _ui, _record) { FakePlanExecutor.new },
      build_records: build_records(dir), node_locks: node_locks(dir),
    )
    repo_blind = Dev::Plan::Accessor.new(
      project_root: Pathname.new(project), ui: ui, issues: issues, settings: FakePlanSettings.new, host_service: NoopHostService.new,
      store: linear_plan_store, executor_factory: ->(_local, _jobs, _err, _ui, _record) { FakePlanExecutor.new },
      build_records: build_records(dir), node_locks: node_locks(dir), tick_locks: tick_locks(dir),
    )
    build_records(dir).create(id: "20261223T100000Z-0001", driver: driver_facts(started_at: Time.utc(2026, 12, 23, 14)))
    machine_builds = Pathname(dir) / "machine-builds"
    machine_state = Pathname(dir) / "machine-state"
    released_lock = machine_state / "dev" / "plan-locks" / "d3mlabs--demo--10.lock"
    released_tick_lock = machine_state / "dev" / "plan-ticks" / "d3mlabs--demo--3.lock"
    released_repository_lock = machine_state / "dev" / "plan-repos" / "d3mlabs--demo.lock"
    [released_lock, released_tick_lock, released_repository_lock].each do |lock|
      FileUtils.mkdir_p(lock.dirname)
      FileUtils.touch(lock)
    end
    previous_builds_dir = ENV.fetch("DEV_PLAN_BUILDS_DIR", nil)
    previous_state_home = ENV.fetch("XDG_STATE_HOME", nil)
    stdin_before = STDIN.dup

    When "guarded, then lifted with the builds dir on the environment and stdin off the terminal"
    root_probed = assert_raises(Dev::HostProbeGuard::ProbedError) { defaults.watch }
    screen_probed = assert_raises(Dev::HostProbeGuard::ProbedError) { blind.watch("20261223T100000Z-0001") }
    locks_probed = assert_raises(Dev::HostProbeGuard::ProbedError) { blind.drive("1", record: "20261223T100000Z-0002", dry: true, environment: {}) }
    tick_locks_probed = assert_raises(Dev::HostProbeGuard::ProbedError) { half_blind.drive("1", record: "20261223T100000Z-0003", dry: true, environment: {}) }
    repository_locks_probed = assert_raises(Dev::HostProbeGuard::ProbedError) { repo_blind.drive("1", record: "20261223T100000Z-0004", dry: true, environment: {}) }
    guard = allow_host_probes
    ENV["DEV_PLAN_BUILDS_DIR"] = machine_builds.to_s
    ENV["XDG_STATE_HOME"] = machine_state.to_s
    STDIN.reopen(File::NULL)
    defaults.watch
    no_terminal = assert_raises(Dev::Plan::Accessor::NoTerminalError) { blind.watch("20261223T100000Z-0001") }
    blind.drive("1", record: "20261223T100000Z-0002", dry: true, environment: {})

    Then "the three locks defaults follow XDG_STATE_HOME: the driver's sweep took the released lock of each kind there"
    root_probed.message.include?("build_records:")
    screen_probed.message.include?("screen_factory:")
    locks_probed.message.include?("node_locks:")
    tick_locks_probed.message.include?("tick_locks:")
    repository_locks_probed.message.include?("repository_locks:")
    notes(ui).fetch(0) == "no builds under #{machine_builds} — `dev plan build <ref> --local` or `--watch` leaves one"
    no_terminal.message == "`dev plan watch 20261223T100000Z-0001` draws a board: it needs a terminal"
    !released_lock.exist?
    !released_tick_lock.exist?
    !released_repository_lock.exist?

    Cleanup
    STDIN.reopen(stdin_before)
    stdin_before.close
    if previous_builds_dir.nil?
      ENV.delete("DEV_PLAN_BUILDS_DIR")
    else
      ENV["DEV_PLAN_BUILDS_DIR"] = previous_builds_dir
    end
    if previous_state_home.nil?
      ENV.delete("XDG_STATE_HOME")
    else
      ENV["XDG_STATE_HOME"] = previous_state_home
    end
    restore_host_probe_guard(guard)
    FileUtils.rm_rf(dir)
  end

  test "watch with a malformed ref is the usage error" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, _issues, _executor = build_plan_env(dir, linear_plan_store)

    When
    accessor.watch("not a ref")

    Then
    raises(Dev::Plan::Accessor::UsageError)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The bytes a Ui's recorded rows make through the plain tier — what a
  # pipe receives when the same rows are spoken to a NoUi.
  #
  # @param rows [Array<Array>] `[kind, text, depth]` rows of a RecordingUi
  # @return [String]
  def plain_bytes(rows)
    out = StringIO.new
    plain = Dev::NoUi.new(out: out)
    rows.each do |kind, text, _depth|
      case kind
      when :frame then plain.frame(text) { nil }
      when :spin then plain.spin(text) { nil }
      when :note then plain.note(text)
      else raise ArgumentError, "unexpected row kind #{kind}"
      end
    end
    out.string
  end

  def driver_facts(started_at:, pid: Process.pid)
    Dev::Plan::BuildRecord::Driver.new(
      ref: demo_ref(1), pid: pid, command: "dev plan build #{REPO}#1 --local", started_at: started_at, checkout: Pathname("/src/demo"),
    )
  end

  test "the selection asks nothing, on a terminal or off one: #{label} (dev#1163)" do
    Given "a plan whose node waits on a node of another plan"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = AnsweringUi.new(answer: answer)
    accessor, _issues, executor = build_plan_env(dir, two_plan_store, ui: ui)
    executor.finish(demo_ref(20), Dev::Plan::Run::Outcome::Failure)

    When
    accessor.build("1", reach: reach, environment: {})

    Then "no question either way; --reach says which plan it enters and runs the node there, bare leaves it waiting"
    ui.questions == []
    ui.rows.fetch(0) == [:frame, "Building #{REPO}#1 (#{reach ? "the reach" : "the subtree"})", 0]
    notes(ui).include?("{{i}} enters demo#2 — runs demo#20") == reach
    ui.rows.include?([:spin, "Reading what #{REPO}#1 waits on beyond its subtree", 1]) == reach
    executor.dispatches.map(&:node) == (reach ? [demo_ref(20)] : [])
    notes(ui).include?("⛔ blocked     demo#10  Base")
    notes(ui).include?("                        ↳ blocked by demo#20 (ready)")
    notes(ui).include?("🟢 ready       demo#20  Prereq (demo#2)") == reach

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                                 | answer | reach
    "bare on a terminal"                  | true   | false
    "bare with no terminal"               | nil    | false
    "--reach on a terminal"               | true   | true
    "--reach with no terminal"            | nil    | true
  end

  test "build stops at a check failure, the finding reported, nothing dispatched" do
    Given "a plan whose root stages a split in its Subtasks"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    store = linear_plan_store.add("#{REPO}#1", title: "Plan", body: STAGED_PLAN_BODY, assignees: [OPERATOR])
    accessor, _issues, executor = build_plan_env(dir, store, ui: ui)

    When
    error = assert_raises(Dev::Plan::Accessor::ChecksFailedError) { accessor.build("1", environment: {}) }

    Then
    error.message == "#{REPO}#1: 1 check failure — the plan does not build until fixed"
    notes(ui).any? { |text| text.start_with?("{{x}} failure: demo#1 a staged `## Subtasks` section") }
    executor.dispatches.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "drive stops at a check failure, the finding in its log and on its stream before any derivation, nothing dispatched" do
    Given "a failing plan"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    failing = linear_plan_store.add("#{REPO}#1", title: "Plan", body: STAGED_PLAN_BODY, assignees: [OPERATOR])
    checked, _issues, executor = build_plan_env(dir, failing, ui: ui)

    When
    check_error = assert_raises(Dev::Plan::Accessor::ChecksFailedError) do
      checked.drive("1", record: "20261223T100000Z-ab12", watch: true, environment: {})
    end

    Then
    check_error.message == "#{REPO}#1: 1 check failure — the plan does not build until fixed"
    notes(ui).any? { |text| text.start_with?("{{x}} failure: demo#1 a staged `## Subtasks` section") }
    executor.dispatches.empty?
    build_records(dir).record("20261223T100000Z-ab12").events.map { |event| event.fetch("event") }.uniq == ["check"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a driver interrupted before its first pass is the typed refusal: nothing ran, there is no tally to write" do
    Given "a store whose read is the interrupt"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    store = linear_plan_store
    store.define_singleton_method(:fetch) { |_ref| raise Interrupt }
    accessor, _issues, _executor = build_plan_env(dir, store)

    When
    error = assert_raises(Dev::Plan::Accessor::BuildStoppedError) { accessor.drive("1", record: "20261223T100000Z-ab12", environment: {}) }

    Then
    error.message == "#{REPO}#1: stopped before its first pass — nothing ran"
    build_records(dir).record("20261223T100000Z-ab12").tally.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a bare build of a leaf whose blocker has no PR is refused naming the blocker and --reach; --reach builds the blocker (dev#1163)" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    refused, _issues, idle = build_plan_env(dir, two_plan_store)
    reaching, _issues, executor = build_plan_env(dir, two_plan_store)
    executor.finish(demo_ref(20), Dev::Plan::Run::Outcome::Failure)

    When
    error = assert_raises(Dev::Plan::Orchestrator::BlockedLeafError) { refused.build("10", environment: {}) }
    reaching.build("10", reach: true, environment: {})

    Then
    error.message == "#{REPO}#10 is blocked by demo#20 (ready) — a blocker with no PR to stack on; `--reach` builds it first"
    idle.dispatches.empty?
    executor.dispatches.map(&:node) == [demo_ref(20)]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "hold puts `held` on the issue and says how it lifts; held again, it says so" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, issues, _executor = build_plan_env(dir, linear_plan_store, ui: ui)

    When
    accessor.hold("1")
    accessor.hold("1")

    Then
    issues.labels(demo_ref(1)) == ["held"]
    ui.rows == [
      [:frame, "Holding #{REPO}#1", 0],
      [:spin, "Putting `held` on #{REPO}#1", 1],
      [:note, "{{v}} held #{REPO}#1 — `dev plan resume #{REPO}#1` or `dev plan build #{REPO}#1` lifts it.", 1],
      [:frame, "Holding #{REPO}#1", 0],
      [:spin, "Putting `held` on #{REPO}#1", 1],
      [:note, "{{v}} #{REPO}#1 is already held.", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#133: the exit from a hold and from a failure is one act. `resume`
  # lifts whichever marks the issue carries, one readback each, and its
  # last line names what it lifted.
  test "resume takes #{label} off the issue, one readback each, and says which; carrying neither, it says so" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, issues, _executor = build_plan_env(dir, linear_plan_store, ui: ui)
    seeded.each { |name| issues.seed_label(demo_ref(1), name) }
    issues.seed_label(demo_ref(1), "manual")

    When
    accessor.resume("1")
    accessor.resume("1")

    Then "the marks are gone and the other label untouched, `held` lifted first; the second resume finds nothing"
    issues.labels(demo_ref(1)) == ["manual"]
    issues.writes.select { |write| write.first == :remove_label }.map(&:last) == removed
    ui.rows == [
      [:frame, "Resuming #{REPO}#1", 0],
      [:spin, "Lifting the marks on #{REPO}#1", 1],
      [:note, "{{v}} resumed #{REPO}#1 — #{lifted}.", 1],
      [:frame, "Resuming #{REPO}#1", 0],
      [:spin, "Lifting the marks on #{REPO}#1", 1],
      [:note, "{{v}} #{REPO}#1 is neither held nor failed, and carries no rework count.", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                 | seeded             | removed            | lifted
    "`held`"              | ["held"]           | ["held"]           | "lifted held"
    "`failed`"            | ["failed"]         | ["failed"]         | "cleared failed"
    "`held` and `failed`" | ["failed", "held"] | ["held", "failed"] | "lifted held and cleared failed"
  end

  test "a hold or a lift whose readback disagrees is the typed error: #{verb} with #{seeded.inspect}" do
    Given "a labels API whose writes change nothing"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, issues, _executor = build_plan_env(dir, linear_plan_store)
    seeded.each { |name| issues.seed_label(demo_ref(1), name) }
    issues.define_singleton_method(:add_labels) { |ref, _names| labels(ref) }
    issues.define_singleton_method(:remove_label) { |ref, _name| labels(ref) }

    When
    error = assert_raises(Dev::Plan::Accessor::HoldError) { accessor.public_send(verb, "1") }

    Then
    error.message == "#{REPO}#1 #{message}"

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    verb     | seeded     | message
    :hold    | []         | "does not carry `held` after the write"
    :resume  | ["held"]   | "still carries `held` after the write"
    :resume  | ["failed"] | "still carries `failed` after the write"
  end

  test "a hold the store refuses is the same typed error, the store's words in it (dev#1278)" do
    Given "a labels API that refuses the write, as gh does for an issue the token cannot write"
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, issues, _executor = build_plan_env(dir, linear_plan_store)
    issues.refuse_placement!

    When
    error = assert_raises(Dev::Plan::Accessor::HoldError) { accessor.hold("1") }

    Then
    error.message == "#{REPO}#1 could not be held — gh api repos/#{REPO}/issues/1/labels failed: HTTP 403"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "hold, resume, rework and build refuse a malformed ref as a usage error" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    accessor, _issues, _executor = build_plan_env(dir, linear_plan_store)

    Expect
    [:hold, :resume, :rework, :build].all? do |verb|
      assert_raises(Dev::Plan::Accessor::UsageError) { accessor.public_send(verb, "nope") }.is_a?(Dev::Plan::Accessor::UsageError)
    end

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#128 (dev#1351): `dev plan rework <node>` renders `BoardActs#rework`
  # — the `rework` label on the node — and looks for no driver.

  # The linear plan with its base built on a PR in the standing given.
  def built_plan_store(mergeable: Dev::Plan::PullRequest::Mergeability::Mergeable, checks: Dev::Plan::PullRequest::Checks::Success)
    pull_request = PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/110", head: "ai/10-base", mergeable: mergeable, checks: checks)
    linear_plan_store.add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", pull_request: pull_request)
  end

  test "rework puts the `rework` label on the node, reads it back and says the row follows — with no driver's record on this machine at all" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, issues, _executor = build_plan_env(dir, built_plan_store(checks: Dev::Plan::PullRequest::Checks::Failure), ui: ui)

    When
    accessor.rework("10")

    Then
    issues.writes == [[:add_labels, "#{REPO}#10", ["rework"]]]
    issues.labels(demo_ref(10)) == ["rework"]
    build_records(dir).newest(demo_ref(1)).nil?
    ui.rows == [
      [:frame, "Asking a rework of #{REPO}#10", 0],
      [:spin, "Putting `rework` on #{REPO}#10", 1],
      [:note, "{{v}} rework asked for #{REPO}#10 — the row follows at the driver's next pass.", 1],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "rework on a node already carrying the label writes nothing and says so" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    ui = RecordingUi.new
    accessor, issues, _executor = build_plan_env(dir, built_plan_store(checks: Dev::Plan::PullRequest::Checks::Failure), ui: ui)
    issues.seed_label(demo_ref(10), "rework")

    When
    accessor.rework("10")

    Then
    issues.writes == []
    ui.rows.last == [:note, "{{v}} a rework of #{REPO}#10 is already asked.", 1]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a rework the act refuses is the typed error with the act's line, nothing written: #{label}" do
    Given
    dir = Dir.mktmpdir("ai-flow-acc-test-")
    store = pull_request ? built_plan_store(mergeable: pull_request) : linear_plan_store
    accessor, issues, _executor = build_plan_env(dir, store)

    When
    error = assert_raises(Dev::Plan::Accessor::HoldError) { accessor.rework("10") }

    Then
    error.message == "#{REPO}#10 #{reason}"
    issues.writes == []

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                | pull_request                                    | reason
    "the PR is a base"   | Dev::Plan::PullRequest::Mergeability::Mergeable | "has a PR whose standing is mergeable, not conflicting or red — nothing to rework"
    "the node has no PR" | nil                                             | "has no open PR to rework"
  end
end
