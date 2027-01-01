# typed: false
# frozen_string_literal: true

require "test_helper"
require "json"
require "dev/plan"
require "support/fake_plan_store"
require "support/plan_pull_requests"

transform!(RSpock::AST::Transformation)
class Dev::Plan::SnapshotTest < Minitest::Test
  PR = PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/9", head: "ai/1-base")

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/plans")
  end

  # plans#1: dev#1 (built) ← dev#2 (ready, manual) ← dev#3 (blocked); dev#3
  # also waits on ai-flow#4, a node of plans#9 held by its label. plans#1
  # is the build user's, so its nodes inherit it as their driver — dev#2
  # excepted, whose own assignee drives it; plans#9 is nobody's (dev#1295).
  def store
    FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: [Dev::Plan::DriverIdentity::BUILD_USER_LOGIN])
      .add("dev#1", title: "Base", parent: "plans#1", pull_request: PR)
      .add("dev#2", title: "Mid", parent: "plans#1", blocked_by: ["dev#1"], labels: ["manual"], assignees: ["me"],
        body: "# Mid\n\nRun `gh label add held`.\n")
      .add("dev#3", title: "Top", parent: "plans#1", blocked_by: ["dev#2", "ai-flow#4"])
      .add("plans#9", title: "Other", labels: ["held"])
      .add("ai-flow#4", title: "Elsewhere", parent: "plans#9")
  end

  def snapshot(root, subtree: false, check: false)
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref(root), subtree: subtree)
    derived = Dev::Plan::Derivation.new(reach: reach).call
    checks = check ? Dev::Plan::Checks.new(reach: reach).call : []
    Dev::Plan::Snapshot.new(reach: reach, derived: derived, checks: checks)
  end

  test "the snapshot carries the schema, the plan, the rows in topological order, the ready set, the critical path and the checks" do
    Given
    data = JSON.parse(snapshot("plans#1", check: true).json)

    Expect
    data["schema"] == "dev-plan-graph/1"
    data["plan"] == "d3mlabs/plans#1"
    data["nodes"].map { |node| node["ref"] } == ["d3mlabs/dev#1", "d3mlabs/ai-flow#4", "d3mlabs/dev#2", "d3mlabs/dev#3"]
    data["nodes"].map { |node| node["state"] } == ["built", "held", "manual", "blocked"]
    data["nodes"].map { |node| node["depth"] } == [0, 0, 1, 2]
    data["ready"] == []
    data["critical_path"] == ["d3mlabs/dev#1", "d3mlabs/dev#2", "d3mlabs/dev#3"]
    data["checks"].map { |check| check["level"] }.uniq == ["notice"]
    data["checks"].all? { |check| check.keys == ["level", "ref", "message"] }
  end

  test "a row carries every fact the issue lists, the external one labelled with its plan" do
    Given
    rows = JSON.parse(snapshot("plans#1").json)["nodes"]
    top = rows.find { |row| row["ref"] == "d3mlabs/dev#3" }
    elsewhere = rows.find { |row| row["ref"] == "d3mlabs/ai-flow#4" }
    mid = rows.find { |row| row["ref"] == "d3mlabs/dev#2" }

    Expect
    top.keys == %w[ref title repo plan state glyph reason depth manual templated sub_plan external blocked_by pr run assignees driver requester]
    top["title"] == "Top"
    top["glyph"] == "⛔"
    elsewhere["glyph"] == "⏸️"
    rows.map { |row| row["glyph"] } == rows.map { |row| Dev::Plan::State.deserialize(row["state"]).glyph }
    top["repo"] == "d3mlabs/dev"
    top["plan"] == "d3mlabs/plans#1"
    top["reason"] == "blocked by d3mlabs/dev#2 (manual), d3mlabs/ai-flow#4 (held by its plan)"
    top["blocked_by"] == ["d3mlabs/dev#2", "d3mlabs/ai-flow#4"]
    top["external"] == false
    elsewhere["plan"] == "d3mlabs/plans#9"
    elsewhere["external"] == true
    elsewhere["reason"] == "held by its plan"
    mid["manual"] == true
    mid["assignees"] == ["me"]
    mid["driver"] == "me"
    top["driver"] == Dev::Plan::DriverIdentity::BUILD_USER_LOGIN
    elsewhere["driver"].nil?
    # dev#1298: the requester beside the driver — a node's own driver, its plan naming no human, falls back to itself
    mid["requester"] == ["me"]
    top["requester"] == [Dev::Plan::DriverIdentity::BUILD_USER_LOGIN]
    elsewhere["requester"].nil?
    mid["templated"] == false
    rows.find { |row| row["ref"] == "d3mlabs/dev#1" }["pr"] == PR.url
    rows.all? { |row| row["run"].nil? }
  end

  test "ready lists the rows a driver would dispatch; failed? reads the checks" do
    Given
    snap = snapshot("dev#2", subtree: true)

    Expect
    snap.ready.map { |row| row.node.ref.to_s } == []
    !snap.failed?
    snapshot("plans#9").ready == []
  end

  # plans#139, *the driver is a column, not a state* (dev#1383): each
  # node's driver is a column beside the state — the login, `—` for
  # nobody — in place of the `— driver <login>` / `— no driver` suffix.
  test "the terminal lines spell refs from the scope's owner, externals labelled with their plan, each node's driver in the column beside the state (dev#1295, dev#1383)" do
    Given
    lines = Dev::Plan::GraphRenderer.new.lines(snapshot("plans#1", check: true))

    Expect
    lines[0] == "🛠️ built       d3mlabs-buildhost  dev#1      Base — https://github.com/d3mlabs/dev/pull/9"
    lines[1] == "⏸️ held        —                  ai-flow#4  Elsewhere (plans#9)"
    lines[2] == "                                             ↳ held by its plan"
    lines[3] == "✋ manual      me                 dev#2      Mid"
    lines[4] == "⛔ blocked     d3mlabs-buildhost  dev#3      Top"
    lines[5] == "                                             ↳ blocked by dev#2 (manual), ai-flow#4 (held by its plan)"
    lines[6] == "ready: nothing"
    lines[7..].all? { |line| line.start_with?("{{i}} notice: ") }
    lines.none? { |line| line.include?("— driver ") || line.include?("— no driver") }
  end

  test "the driver and ref columns start at one offset on every line, the glyphs' widths and selectors notwithstanding" do
    Given
    column = Dev::Plan::StateColumn.new
    lines = Dev::Plan::GraphRenderer.new.lines(snapshot("plans#1")).reject { |line| line.start_with?(" ") }.first(4)
    drivers = ["d3mlabs-buildhost", "—", "me", "d3mlabs-buildhost"]
    refs = ["dev#1", "ai-flow#4", "dev#2", "dev#3"]

    When
    driver_offsets = lines.zip(drivers).map { |line, driver| Dev::Plan::DisplayWidth.cells(T.must(line[0...line.index(driver)])) }
    ref_offsets = lines.zip(refs).map { |line, ref| Dev::Plan::DisplayWidth.cells(T.must(line[0...line.index(ref)])) }

    Then
    driver_offsets.uniq == [column.width + 1]
    ref_offsets.uniq == [column.width + 1 + "d3mlabs-buildhost".size + 2]
    lines.map { |line| line.count("\u{FE0F}") } == [1, 1, 0, 0]
  end

  test "a row wider than the terminal wraps under its title column — the glyph and the ref once per row, a link whole on its own line — and the check rows under their word (dev#1152)" do
    Given "a terminal too narrow for the built row's link and the blocked row's reasons"
    renderer = Dev::Plan::GraphRenderer.new
    snap = snapshot("plans#1", check: true)
    width = 80

    When
    lines = renderer.lines(snap, width: width)
    unwrapped = renderer.lines(snap)

    Then
    lines.first(8) == [
      "🛠️ built       d3mlabs-buildhost  dev#1      Base —",
      "                                             https://github.com/d3mlabs/dev/pull/9",
      "⏸️ held        —                  ai-flow#4  Elsewhere (plans#9)",
      "                                             ↳ held by its plan",
      "✋ manual      me                 dev#2      Mid",
      "⛔ blocked     d3mlabs-buildhost  dev#3      Top",
      "                                             ↳ blocked by dev#2 (manual),",
      "                                               ai-flow#4 (held by its plan)",
    ]
    lines.count { |line| line.include?("🛠️") } == 1
    lines.all? { |line| Dev::Plan::DisplayWidth.cells(CLI::UI.fmt(line, enable_color: false)) <= width || line.lstrip.start_with?("https://") }
    lines.select { |line| line.start_with?("{{i}} ") }.size == unwrapped.count { |line| line.start_with?("{{i}} ") }
    lines.select { |line| line.start_with?("  ") && !line.start_with?("   ") }.all? { |line| !line.include?("{{") }
    renderer.rows(snap).map(&:indent).uniq == [45, 7, 2]
  end

  test "the renderer calls out the ready set and marks failures with the x glyph" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf", blocked_by: ["other/private#3"])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#1"))
    derived = Dev::Plan::Derivation.new(reach: reach).call
    checks = Dev::Plan::Checks.new(reach: reach).call
    snap = Dev::Plan::Snapshot.new(reach: reach, derived: derived, checks: checks)

    When
    lines = Dev::Plan::GraphRenderer.new.lines(snap)

    Then
    lines.first(2) == ["⛔ blocked     —  dev#1  Leaf", "                         ↳ blocked by other/private#3 (cannot be read)"]
    lines.include?("ready: nothing")
    lines.include?("{{x}} failure: other/private#3 cannot be read: other/private#3 cannot be read")
    snap.failed?
  end

  test "a lone ready leaf: the ready line names it and the render has no check lines" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf")
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#1"))
    snap = Dev::Plan::Snapshot.new(reach: reach, derived: Dev::Plan::Derivation.new(reach: reach).call, checks: [])

    Expect
    Dev::Plan::GraphRenderer.new.lines(snap) == ["🟢 ready       —  dev#1  Leaf", "ready: dev#1"]
    snap.to_h["ready"] == ["d3mlabs/dev#1"]
    snap.to_h["critical_path"] == ["d3mlabs/dev#1"]
  end

  test "a sub-plan row says how many nodes it stands for; the org view's rows have no plan" do
    Given
    reach = Dev::Plan::GraphReader.new(store: store).org("d3mlabs/plans")
    snap = Dev::Plan::Snapshot.new(reach: reach, derived: Dev::Plan::Derivation.new(reach: reach).call, checks: [])

    Expect
    snap.to_h["plan"] == "d3mlabs/plans"
    snap.to_h["nodes"].map { |row| [row["ref"], row["state"], row["plan"], row["sub_plan"]] } == [
      ["d3mlabs/plans#9", "held", nil, true],
      ["d3mlabs/plans#1", "ready", nil, true],
    ]
    Dev::Plan::GraphRenderer.new.lines(snap).first(2) == [
      "⏸️ held        —                  plans#9  Other — sub-plan of 1",
      "                                           ↳ held",
    ]
  end
end
