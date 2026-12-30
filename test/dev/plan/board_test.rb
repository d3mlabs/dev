# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "set"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/fake_plan_executor"
require "support/fake_plan_store"
require "support/fake_label_store"
require "support/fake_screen"
require "support/recording_ui"

# The board as a pure function (dev#1155): a recorded stream — the
# `dev-plan-build/1` objects a driver writes — into a BoardState, a
# scripted key sequence through Board, and the lines BoardRenderer makes
# of them at a width and height; no terminal. The session test drives
# the same parts over real record files with a FakeScreen.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BoardTest < Minitest::Test
  Key = Dev::Plan::Key
  Status = Dev::Plan::BuildRecord::Status
  REPO = "d3mlabs/demo"
  PLANS = "d3mlabs/plans"

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO, default_org: "d3mlabs")
  end

  def state(ref_text, state, plan:, title: "Node", sub_plan: false, nodes: 0, external: false, reason: nil, pr: nil, pull_request: nil, run: nil)
    {
      "schema" => "dev-plan-build/1", "event" => "state", "ref" => ref(ref_text).to_s, "plan" => ref(plan).to_s, "title" => title,
      "state" => state, "glyph" => Dev::Plan::State.deserialize(state).glyph, "reason" => reason, "pr" => pr || pull_request&.fetch("url"),
      "pull_request" => pull_request, "run" => run, "external" => external, "sub_plan" => sub_plan, "nodes" => nodes,
    }
  end

  # A built node's open PR as the stream's `state` event carries it
  # (dev#1180): `number` is the PR's own, in the repo's one sequence of
  # issues and PRs; the standing and its glyph are spelled by the test,
  # since that is what the board prints.
  def pull_request(number, title:, mergeable: "mergeable", checks: "success", standing: "mergeable", glyph: "✋",
    workflows_patch: false, patch_comment: nil)
    {
      "ref" => "#{REPO}##{number}", "url" => "https://github.com/#{REPO}/pull/#{number}", "head" => "ai/#{number}-x", "title" => title,
      "mergeable" => mergeable, "checks" => checks, "workflows_patch" => workflows_patch, "patch_comment" => patch_comment,
      "standing" => standing, "glyph" => glyph,
    }
  end

  # A built node whose PR carries `workflows-patch` (dev#1181): 🧩, the
  # patch in the node's comment the PR body points at.
  def patched_pull_request(number, title:)
    pull_request(
      number, title: title, standing: "patch", glyph: "🧩", workflows_patch: true,
      patch_comment: "https://github.com/#{REPO}/issues/10#issuecomment-77",
    )
  end

  def dispatch(ref_text, plan:, id:, sub_plan: false)
    {
      "schema" => "dev-plan-build/1", "event" => "dispatch", "ref" => ref(ref_text).to_s, "plan" => ref(plan).to_s, "id" => id,
      "driver_run" => nil, "run" => "local:#{id}", "sub_plan" => sub_plan, "bases" => [], "dry" => false,
    }
  end

  def tally(built: [], failed: [])
    {
      "schema" => "dev-plan-build/1", "event" => "tally", "plan" => "#{PLANS}#1", "built" => built.map { |text| ref(text).to_s },
      "failed" => failed.map { |text| ref(text).to_s }, "busy" => [], "held" => [], "not_planned" => [], "manual" => [],
      "worktrees" => {}, "logs" => {},
    }
  end

  # The parent driver's stream: a plan with a leaf, a sub-plan and an
  # upstream blocker, as the orchestrator speaks it over two passes. A
  # built node carries its PR, numbered after the repo's issues.
  def parent_stream
    [
      state("demo#10", "running", plan: "plans#1", title: "Base", run: "local:20261223T100000Z-0010"),
      state("plans#2", "running", plan: "plans#1", title: "Sub-plan", sub_plan: true, nodes: 3, run: "local:20261223T100000Z-0002"),
      state("demo#30", "built", plan: "plans#3", title: "Prereq elsewhere", external: true, pull_request: pull_request(130, title: "Prereq: the PR")),
      dispatch("demo#10", plan: "plans#1", id: "20261223T100000Z-0010"),
      dispatch("plans#2", plan: "plans#1", id: "20261223T100000Z-0002", sub_plan: true),
      state("demo#10", "built", plan: "plans#1", title: "Base", pull_request: pull_request(110, title: "Base: the PR")),
    ]
  end

  # The sub-plan driver's own stream: its two nodes, one built, one running.
  def child_stream
    [
      state("demo#21", "built", plan: "plans#2", title: "First of sub", pull_request: pull_request(121, title: "First: the PR")),
      state("demo#22", "running", plan: "plans#2", title: "Second of sub", run: "local:20261223T100100Z-0022"),
    ]
  end

  def board_state(parent: parent_stream, child: child_stream)
    Dev::Plan::BoardState.new.tap do |board_state|
      parent.each { |event| board_state.apply(event, own: true) }
      child.each { |event| board_state.apply(event, own: false) }
    end
  end

  def renderer
    Dev::Plan::BoardRenderer.new
  end

  def lines(board_state, board, width: 100, height: 10, status: Status::Running, paused: board_state.paused?, notice: nil)
    renderer.lines(
      board_state, board, from: PLANS, title: "plans#1 · running · 20261223T100000Z-0001", status: status, paused: paused, notice: notice,
      width: width, height: height,
    )
  end

  # The board's keys line on a leaf row that is not held, the driver driving.
  LEAF_KEYS = "↑↓ move · ⏎ details · ← → fold · h hold · p pause · o open link · q detach"
  PULL_REQUEST_KEYS = "↑↓ move · ⏎ open · ← → fold · p pause · o open link · q detach"
  LOG_KEYS = "esc back · q detach"

  # A `check` event as the driver's `check_before_build` writes it (dev#1224's stream).
  def check(level, message, ref_text: nil, plan: "plans#1")
    { "schema" => "dev-plan-build/1", "event" => "check", "plan" => ref(plan).to_s, "level" => level, "ref" => ref_text && ref(ref_text).to_s, "message" => message }
  end

  # A `pause` event as the driver writes it at each pass's head (dev#1225).
  def pause_event(paused, plan: "plans#1")
    { "schema" => "dev-plan-build/1", "event" => "pause", "plan" => ref(plan).to_s, "paused" => paused }
  end

  test "a BoardState keeps each node's last state event, the tree by `plan`, a sub-plan's driver by its dispatch, and the own driver's tally alone" do
    Given
    tree = board_state

    When
    tree.apply(tally(built: ["demo#99"]), own: false)
    before = tree.tally
    tree.apply(tally(built: ["demo#10"]), own: true)

    Then "rows in first-seen order, demo#10's row its last event; roots are the rows whose plan is no row"
    tree.rows.map { |row| [row.ref.to_s, row.state.serialize] } ==
      [["#{REPO}#10", "built"], ["#{PLANS}#2", "running"], ["#{REPO}#30", "built"], ["#{REPO}#21", "built"], ["#{REPO}#22", "running"]]
    tree.roots.map { |row| row.ref.to_s } == ["#{REPO}#10", "#{PLANS}#2", "#{REPO}#30"]
    tree.children(ref("plans#2")).map { |row| row.ref.to_s } == ["#{REPO}#21", "#{REPO}#22"]
    tree.progress(ref("plans#2")) == [1, 2]
    tree.sub_plan_dispatches == { ref("plans#2") => "20261223T100000Z-0002" }
    tree.row(ref("demo#10")).page == "https://github.com/d3mlabs/demo/issues/10"
    tree.row(ref("demo#22")).page == "https://github.com/d3mlabs/demo/issues/22"
    tree.row(ref("demo#10")).pull_request.ref == ref("demo#110")
    tree.row(ref("demo#10")).pr == "https://github.com/d3mlabs/demo/pull/110"
    tree.row(ref("demo#22")).pull_request.nil?
    before.nil?
    tree.tally.fetch("built") == ["#{REPO}#10"]
  end

  test "a BoardState reads a pass in flight off any row's last state — #{label}: #{in_flight} (dev#1227)" do
    Given "the stream's state events, one per [ref, state] in order"
    tree = Dev::Plan::BoardState.new
    events.each { |ref_text, row_state| tree.apply(state(ref_text, row_state, plan: "plans#1"), own: true) }

    Expect
    tree.in_flight? == in_flight

    Where
    label                               | events                                                                                   | in_flight
    "nothing yet"                       | []                                                                                       | false
    "ready, built, failed, held"        | [["demo#10", "ready"], ["demo#11", "built"], ["demo#12", "failed"], ["demo#13", "held"]] | false
    "a queued pass"                     | [["demo#10", "ready"], ["demo#11", "queued"]]                                            | true
    "a running pass"                    | [["demo#10", "running"]]                                                                 | true
    "a pass that ran, then concluded"   | [["demo#10", "running"], ["demo#10", "built"]]                                           | false
    "a sub-plan's driver running"       | [["plans#2", "running"]]                                                                 | true
  end

  test "a node the driver just dispatched renders ⏳ off the driver's own first pass, before any pass finishes (dev#1162)" do
    Given "a driver over a plan of one node, its first pass's stream as the record holds it"
    store = FakePlanStore.new.add("plans#1", title: "Plan").add("demo#10", title: "Base", parent: "plans#1")
    executor = FakePlanExecutor.new
    events = []
    driver = Dev::Plan::Orchestrator.new(
      graph_reader: Dev::Plan::GraphReader.new(store: store), executor: executor, listener: ->(event) { events << event },
      requester: "operator", runner: "local", watch_tick: 30,
    )
    driver.reconcile(ref("plans#1"))
    tree = Dev::Plan::BoardState.new

    When
    events.each { |event| tree.apply(JSON.parse(event.json), own: true) }

    Then "the row is the node's last state, running with its run; nothing the board inferred from the dispatch"
    tree.row(ref("demo#10")).state == Dev::Plan::State::Running
    lines(tree, Dev::Plan::Board.new).fetch(1) == "❯   ⏳ running     demo#10  Base — fake:#{executor.dispatches.fetch(0).id}"
  end

  test "the board renders the rows in graph's columns, a sub-plan collapsed with `N of M`, the footer where the build is, every line within the width" do
    Given
    tree = board_state

    When
    drawn = lines(tree, Dev::Plan::Board.new)

    Then "a built node's PR is a row of its own under it, one level in, the PR's page on that row (dev#1180)"
    drawn == [
      "plans#1 · running · 20261223T100000Z-0001",
      "❯   🛠️ built       demo#10   Base",
      "      ✋ mergeable   demo#110  Base: the PR — https://github.com/d3mlabs/demo/pull/110",
      "  ▸ ⏳ running     plans#2   Sub-plan — 1 of 2 — local:20261223T100000Z-0002",
      "    🛠️ built       demo#30   Prereq elsewhere (plans#3)",
      "      ✋ mergeable   demo#130  Prereq: the PR — https://github.com/d3mlabs/demo/pull/130",
      "",
      "",
      "driving",
      LEAF_KEYS,
    ]
    drawn.size == 10
    lines(tree, Dev::Plan::Board.new, width: 30).all? { |line| Dev::Plan::DisplayWidth.cells(line) <= 30 }
    lines(tree, Dev::Plan::Board.new, width: 30).fetch(1) == "❯   🛠️ built       demo#10   …"
  end

  # dev#1180's table: ⏳ while checks run or GitHub has yet to compute
  # mergeability, ❌ conflicting or a check failed, ✋ mergeable and green;
  # a merged PR is the node's `done` and has no row. The board prints the
  # glyph and standing the stream carries.
  test "a built node's PR row reads #{glyph} #{standing} — #{label}" do
    Given
    stream = [
      state("demo#10", "built", plan: "plans#1", title: "Base",
        pull_request: pull_request(110, title: "Base: the PR", mergeable: mergeable, checks: checks, standing: standing, glyph: glyph)),
      state("demo#11", "ready", plan: "plans#1", title: "Next"),
    ]
    tree = board_state(parent: stream, child: [])

    Expect
    lines(tree, Dev::Plan::Board.new)[1..3] == [
      "❯   🛠️ built       demo#10   Base",
      "      #{glyph} #{standing.ljust(11)} demo#110  Base: the PR — https://github.com/d3mlabs/demo/pull/110",
      "    🟢 ready       demo#11   Next",
    ]

    Where
    label                  | mergeable     | checks    | standing    | glyph
    "checks running"       | "mergeable"   | "pending" | "pending"   | "⏳"
    "mergeability unknown" | "unknown"     | "success" | "pending"   | "⏳"
    "conflicting"          | "conflicting" | "success" | "red"       | "❌"
    "a check failed"       | "mergeable"   | "failure" | "red"       | "❌"
    "mergeable and green"  | "mergeable"   | "success" | "mergeable" | "✋"
  end

  test "a built node whose PR carries `workflows-patch` reads 🧩 patch with the notice, as the stream's caption carries it (dev#1181)" do
    Given
    stream = [
      state("demo#10", "built", plan: "plans#1", title: "Base", pull_request: patched_pull_request(110, title: "Base: the PR")),
      state("demo#11", "ready", plan: "plans#1", title: "Next"),
    ]
    tree = board_state(parent: stream, child: [])

    Expect
    lines(tree, Dev::Plan::Board.new, width: 130)[1..3] == [
      "❯   🛠️ built       demo#10   Base",
      "      🧩 patch       demo#110  Base: the PR — workflow patch awaits an operator push — https://github.com/d3mlabs/demo/pull/110",
      "    🟢 ready       demo#11   Next",
    ]
  end

  test "a node done with its workflow patch unapplied says so on its row: the stream's reason is the derivation's caveat (dev#1181)" do
    Given
    stream = [
      state("demo#10", "done", plan: "plans#1", title: "Base", pr: "https://github.com/d3mlabs/demo/pull/110",
        reason: "merged with its workflow patch unapplied"),
    ]
    tree = board_state(parent: stream, child: [])

    Expect
    lines(tree, Dev::Plan::Board.new)[1..2] == [
      "❯   ✅ done        demo#10  Base — https://github.com/d3mlabs/demo/pull/110",
      "                            ↳ merged with its workflow patch unapplied",
    ]
  end

  test "a done node has no PR row: its merged PR is the node's line's link, as a stream without the object draws it" do
    Given
    stream = [
      state("demo#10", "done", plan: "plans#1", title: "Base", pr: "https://github.com/d3mlabs/demo/pull/110"),
      state("demo#11", "ready", plan: "plans#1", title: "Next"),
    ]
    tree = board_state(parent: stream, child: [])

    Expect
    lines(tree, Dev::Plan::Board.new)[1..3] == [
      "❯   ✅ done        demo#10  Base — https://github.com/d3mlabs/demo/pull/110",
      "    🟢 ready       demo#11  Next",
      "",
    ]
    Dev::Plan::Board.new.entries(tree).size == 2
  end

  test "a built sub-plan counts as progress only when every node's PR is a base: a red PR among them holds the count" do
    Given
    parent = [state("plans#2", "built", plan: "plans#1", title: "Sub-plan", sub_plan: true, nodes: 2)]
    child = [
      state("demo#21", "built", plan: "plans#2", title: "Green", pull_request: pull_request(121, title: "Green PR")),
      state("demo#22", "built", plan: "plans#2", title: "Red", pull_request: pull_request(122, title: "Red PR", checks: "failure", standing: "red", glyph: "❌")),
    ]
    tree = board_state(parent: parent, child: child)

    Expect
    tree.progress(ref("plans#2")) == [1, 2]
    # The built sub-plan is judged through its children: the red PR holds it back from its own plan's count.
    tree.progress(ref("plans#1")) == [0, 1]
  end

  test "a built sub-plan whose every PR is a base counts as progress for its plan" do
    Given
    parent = [state("plans#2", "built", plan: "plans#1", title: "Sub-plan", sub_plan: true, nodes: 1)]
    child = [state("demo#21", "built", plan: "plans#2", title: "Green", pull_request: pull_request(121, title: "Green PR"))]
    tree = board_state(parent: parent, child: child)

    Expect
    tree.progress(ref("plans#1")) == [1, 1]
  end

  test "keys: ↓ moves, → expands the sub-plan under the cursor (its nodes indented, in stream order), ← collapses, Space and Enter toggle, ← on a child goes to its plan; state keyed by ref" do
    Given
    tree = board_state
    fresh = Dev::Plan::Board.new

    When
    board = [Key::Down, Key::Down, Key::Right].reduce(fresh) { |current, key| current.press(key, tree) }
    expanded = lines(tree, board)
    down_into = board.press(Key::Down, tree)
    back_up = down_into.press(Key::Left, tree)
    collapsed = back_up.press(Key::Left, tree)
    toggled = collapsed.press(Key::Space, tree).press(Key::Enter, tree)

    Then "a PR row sits one level under its node, before a sub-plan's children; ← on it goes to its node, → and Space leave it"
    expanded[1..6] == [
      "    🛠️ built       demo#10   Base",
      "      ✋ mergeable   demo#110  Base: the PR — https://github.com/d3mlabs/demo/pull/110",
      "❯ ▾ ⏳ running     plans#2   Sub-plan — 1 of 2 — local:20261223T100000Z-0002",
      "      🛠️ built       demo#21   First of sub",
      "        ✋ mergeable   demo#121  First: the PR — https://github.com/d3mlabs/demo/pull/121",
      "      ⏳ running     demo#22   Second of sub — local:20261223T100100Z-0022",
    ]
    board.expanded == Set[ref("plans#2")]
    board.focus == ref("plans#2")
    down_into.focus == ref("demo#21")
    back_up.focus == ref("plans#2")
    back_up.expanded == Set[ref("plans#2")]
    collapsed.expanded == Set.new
    collapsed.entries(tree).size == 5
    toggled.expanded == Set.new
    board.press(Key::Up, tree).focus == ref("demo#110")
    board.press(Key::Up, tree).press(Key::Up, tree).focus == ref("demo#10")
    board.press(Key::Up, tree).press(Key::Left, tree).focus == ref("demo#10")
    board.press(Key::Up, tree).press(Key::Right, tree).focus == ref("demo#110")
    board.press(Key::Up, tree).press(Key::Space, tree).expanded == Set[ref("plans#2")]
    down_into.press(Key::Down, tree).focus == ref("demo#121")
    down_into.press(Key::Down, tree).press(Key::Down, tree).focus == ref("demo#22")
    (1..4).reduce(board) { |current, _| current.press(Key::Down, tree) }.focus == ref("demo#30")
    fresh.press(Key::Right, tree).equal?(fresh)
    fresh.press(Key::Open, tree).equal?(fresh)
  end

  # A node's reason — what blocks it, what holds it — is a line of its
  # own under the row, at the title column and opening with ↳: a long
  # title cut at the screen's edge no longer takes the reason with it.
  test "a row's reason is a subline at the title column; the screen's edge cuts each line on its own" do
    Given "a blocked leaf with a long title"
    title = "A title long enough to reach the edge of a narrow screen and then some"
    stream = [
      state("demo#10", "built", plan: "plans#1", title: "Base", pr: "https://github.com/d3mlabs/demo/pull/10"),
      state("demo#11", "blocked", plan: "plans#1", title: title, reason: "blocked by demo#10 (built), plans#3 (held by its plan)"),
    ]
    tree = board_state(parent: stream, child: [])

    When
    drawn = lines(tree, Dev::Plan::Board.new)
    narrow = lines(tree, Dev::Plan::Board.new, width: 60)

    Then
    drawn[1..3] == [
      "❯   🛠️ built       demo#10  Base — https://github.com/d3mlabs/demo/pull/10",
      "    ⛔ blocked     demo#11  #{title}",
      "                            ↳ blocked by demo#10 (built), plans#3 (held by its plan)",
    ]
    narrow[2..3] == [
      "    ⛔ blocked     demo#11  A title long enough to reach th…",
      "                            ↳ blocked by demo#10 (built), p…",
    ]
    narrow.all? { |line| Dev::Plan::DisplayWidth.cells(line) <= 60 }
  end

  test "scrolling to a focused row keeps its subline on the screen too" do
    Given "six leaves, the last one blocked, a screen with three rows for them"
    stream = (1..5).map { |n| state("demo##{n}", "ready", plan: "plans#1", title: "N#{n}") }
    stream << state("demo#6", "blocked", plan: "plans#1", title: "N6", reason: "blocked by demo#5 (ready)")
    tree = board_state(parent: stream, child: [])
    heights = ->(entry) { renderer.entry_height(tree, entry) }

    When
    at_bottom = (1..5).reduce(Dev::Plan::Board.new) { |board, _| board.press(Key::Down, tree) }
      .scrolled_to_focus(tree, height: renderer.rows_height(6), height_of: heights)

    Then "the two rows above it would have left no room for its subline"
    at_bottom.scroll == 4
    lines(tree, at_bottom, height: 6)[1..3] == [
      "    🟢 ready       demo#5  N5",
      "❯   ⛔ blocked     demo#6  N6",
      "                           ↳ blocked by demo#5 (ready)",
    ]
  end

  test "a board taller than the screen scrolls to keep the cursor shown: down past the bottom, up past the top" do
    Given "six leaves, a screen with three rows for them"
    stream = (1..6).map { |n| state("demo##{n}", "ready", plan: "plans#1", title: "N#{n}") }
    tree = board_state(parent: stream, child: [])
    rows_height = renderer.rows_height(6)

    When
    at_bottom = (1..5).reduce(Dev::Plan::Board.new) { |board, _| board.press(Key::Down, tree) }.scrolled_to_focus(tree, height: rows_height)
    back_to_top = (1..5).reduce(at_bottom) { |board, _| board.press(Key::Up, tree) }.scrolled_to_focus(tree, height: rows_height)

    Then
    rows_height == 3
    at_bottom.scroll == 3
    lines(tree, at_bottom, height: 6)[1..3].map { |line| line[/demo#\d/] } == ["demo#4", "demo#5", "demo#6"]
    lines(tree, at_bottom, height: 6).fetch(3).start_with?("❯")
    back_to_top.scroll == 0
    lines(tree, back_to_top, height: 6).fetch(1).start_with?("❯")
  end

  test "the footer is the tally once written, `abandoned` for a driver that died without one; a sub-plan whose driver has not spoken counts by the store's count" do
    Given
    tree = board_state(child: [])
    tree.apply(tally(built: ["demo#10"], failed: ["demo#22"]), own: true)
    abandoned = board_state(child: [])

    Expect
    lines(tree, Dev::Plan::Board.new, status: Status::Finished).fetch(-2) == "tally — built: demo#10 · failed: demo#22"
    lines(tree, Dev::Plan::Board.new).fetch(3).include?("Sub-plan — 0 of 3 —")
    lines(abandoned, Dev::Plan::Board.new, status: Status::Abandoned).fetch(-2) == "abandoned — the driver died without a tally"
    renderer.log_lines(title: "demo#10  Base — /tmp/10.log", text: "", width: 40, height: 5) ==
      ["demo#10  Base — /tmp/10.log", "(no output yet)", "", "", LOG_KEYS]
    renderer.log_lines(title: "t", text: "one\ntwo\nthree\rthree!\nfour\n", width: 40, height: 5) == ["t", "three!", "four", "", LOG_KEYS]
  end

  test "the footer says a hold the own driver announced until its next pass speaks, and names the error a tally ended on (dev#1222)" do
    Given "a driver holding for GitHub's reset; one whose hold a pass then ended; one whose tally carries an error"
    wait = { "schema" => "dev-plan-build/1", "event" => "wait", "plan" => "#{PLANS}#1", "until" => "2026-12-28T11:59:29Z", "reason" => "gh: API rate limit exceeded" }
    holding = board_state(child: [])
    holding.apply(wait, own: true)
    resumed = board_state(child: [])
    resumed.apply(wait, own: true)
    resumed.apply(parent_stream.find { |event| event["event"] == "state" }, own: true)
    child_holding = board_state(child: [])
    child_holding.apply(wait, own: false)
    errored = board_state(child: [])
    errored.apply(tally(built: ["demo#10"]).merge("error" => "gh api graphql failed: 502"), own: true)

    Expect
    lines(holding, Dev::Plan::Board.new).fetch(-2) == "waiting until 2026-12-28T11:59:29Z — gh: API rate limit exceeded"
    lines(resumed, Dev::Plan::Board.new).fetch(-2) == "driving"
    lines(child_holding, Dev::Plan::Board.new).fetch(-2) == "driving"
    lines(errored, Dev::Plan::Board.new, status: Status::Finished).fetch(-2) == "tally — built: demo#10 — error: gh api graphql failed: 502"
  end

  # plans#136: the footer carries what the own driver's last pass cost
  # against the hour, from its last `budget` event, after where the
  # driver is; a tally or an abandoned driver is the footer whole.
  test "the footer shows the budget from the last `budget` event — #{label} (plans#136)" do
    Given "the board's own driver said two budgets; the second stands"
    resets_at = Time.utc(2026, 12, 29, 16, 34, 7)
    budget = lambda do |cost, remaining|
      { "schema" => "dev-plan-build/1", "event" => "budget", "plan" => "#{PLANS}#1", "cost" => cost, "remaining" => remaining, "resets_at" => "2026-12-29T16:34:07Z" }
    end
    tree = Dev::Plan::BoardState.new
    tree.apply(budget.call(131, 4251), own: true)
    tree.apply(budget.call(31, 4120), own: true)
    later.each { |event, own| tree.apply(event, own: own) }
    caption = "budget 4,120 left · this pass 31 · resets #{resets_at.getlocal.strftime("%H:%M")}"

    Expect "the footer whole on a screen wide enough for it; a narrower one cuts it as any line"
    tree.budget.fetch("cost") == 31
    lines(tree, Dev::Plan::Board.new, status: status, paused: paused, width: 140).fetch(-2) == footer.call(caption)

    Where
    label | later | status | paused | footer
    "driving" | [] | Status::Running | false | ->(caption) { "driving · #{caption}" }
    "paused" | [] | Status::Running | true | ->(caption) { "paused — nothing dispatched until b · #{caption}" }
    "holding for the reset" | [[{ "schema" => "dev-plan-build/1", "event" => "wait", "plan" => "#{PLANS}#1", "until" => "2026-12-29T16:34:07Z", "reason" => "gh: API rate limit exceeded" }, true]] | Status::Running | false | ->(caption) { "waiting until 2026-12-29T16:34:07Z — gh: API rate limit exceeded · #{caption}" }
    "at a lull" | [[{ "schema" => "dev-plan-build/1", "event" => "state", "ref" => "#{REPO}#10", "plan" => "#{PLANS}#1", "title" => "Base", "state" => "built", "glyph" => "🛠️", "reason" => nil, "pr" => nil, "pull_request" => nil, "run" => nil, "external" => false, "sub_plan" => false, "nodes" => 0 }, true]] | Status::Running | false | ->(caption) { "driving — nothing ready: 1 PR to merge · #{caption}" }
    "the tally is the footer whole" | [[{ "schema" => "dev-plan-build/1", "event" => "tally", "plan" => "#{PLANS}#1", "built" => ["#{REPO}#10"], "failed" => [], "busy" => [], "held" => [], "not_planned" => [], "manual" => [], "worktrees" => {}, "logs" => {} }, true]] | Status::Finished | false | ->(_caption) { "tally — built: demo#10" }
    "abandoned is the footer whole" | [] | Status::Abandoned | false | ->(_caption) { "abandoned — the driver died without a tally" }
  end

  test "a child driver's `budget` is its own, not the board's; a board that never heard one shows the driver's state alone" do
    Given
    resets_at = "2026-12-29T16:34:07Z"
    child_budget = { "schema" => "dev-plan-build/1", "event" => "budget", "plan" => "#{PLANS}#2", "cost" => 31, "remaining" => 4120, "resets_at" => resets_at }
    child_said = board_state(child: [])
    child_said.apply(child_budget, own: false)
    silent = board_state(child: [])

    Expect
    child_said.budget.nil?
    lines(child_said, Dev::Plan::Board.new).fetch(-2) == "driving"
    silent.budget.nil?
    lines(silent, Dev::Plan::Board.new).fetch(-2) == "driving"
  end

  # plans#136: the footer carries the tick the own driver is paced to,
  # from its last `paced` event, after the budget line, until its next
  # pass speaks — a pass that says no `paced` waits its own tick.
  test "the footer shows `paced` from the own driver's last `paced` event until its next pass speaks; a child's is its own; a kind the board does not know is left unread" do
    Given "a driver that said its budget and a pacing; one whose next pass then spoke; one whose child driver paced; one that heard a kind it does not know"
    budget = { "schema" => "dev-plan-build/1", "event" => "budget", "plan" => "#{PLANS}#1", "cost" => 44, "remaining" => 180, "resets_at" => "2026-12-29T16:34:07Z" }
    paced = { "schema" => "dev-plan-build/1", "event" => "paced", "plan" => "#{PLANS}#1", "tick" => 240, "resets_at" => "2026-12-29T16:34:07Z" }
    unheard = { "schema" => "dev-plan-build/1", "event" => "event-9", "plan" => "#{PLANS}#1", "tick" => 240 }
    budget_caption = "budget 180 left · this pass 44 · resets #{Time.utc(2026, 12, 29, 16, 34, 7).getlocal.strftime("%H:%M")}"
    pacing = board_state(child: [])
    pacing.apply(budget, own: true)
    pacing.apply(paced, own: true)
    spoken = board_state(child: [])
    spoken.apply(budget, own: true)
    spoken.apply(paced, own: true)
    spoken.apply(parent_stream.find { |event| event["event"] == "state" }, own: true)
    child_paced = board_state(child: [])
    child_paced.apply(paced, own: false)
    older = board_state(child: [])
    older.apply(unheard, own: true)

    Expect
    pacing.paced.fetch("tick") == 240
    lines(pacing, Dev::Plan::Board.new, width: 140).fetch(-2) == "driving · #{budget_caption} · paced 4 m"
    spoken.paced.nil?
    lines(spoken, Dev::Plan::Board.new, width: 140).fetch(-2) == "driving · #{budget_caption}"
    child_paced.paced.nil?
    lines(child_paced, Dev::Plan::Board.new).fetch(-2) == "driving"
    older.paced.nil?
    lines(older, Dev::Plan::Board.new).fetch(-2) == "driving"
    lines(older, Dev::Plan::Board.new) == lines(board_state(child: []), Dev::Plan::Board.new)
  end

  test "the footer names the driver's execution state off its `pause` events: paused until the flag lifts, driving otherwise; a child driver's flag is its own (dev#1225)" do
    Given "a driver that said it is paused; one that said so then lifted it; one whose sub-plan's driver is paused; one that never said"
    pause = pause_event(true)
    drive = pause_event(false)
    paused = board_state(child: [])
    paused.apply(pause, own: true)
    lifted = board_state(child: [])
    lifted.apply(pause, own: true)
    lifted.apply(drive, own: true)
    child_paused = board_state(child: [])
    child_paused.apply(pause, own: false)
    silent = board_state(child: [])

    Expect
    paused.paused?
    lines(paused, Dev::Plan::Board.new).fetch(-2) == "paused — nothing dispatched until b"
    !lifted.paused?
    lines(lifted, Dev::Plan::Board.new).fetch(-2) == "driving"
    !child_paused.paused?
    lines(child_paused, Dev::Plan::Board.new).fetch(-2) == "driving"
    !silent.paused?
    lines(silent, Dev::Plan::Board.new).fetch(-2) == "driving"
  end

  test "the footer counts the lull from the rows' last states — #{label} (dev#1232)" do
    Given "each row as its last `state` event said it: ref, state, plan — a `plans#` ref a sub-plan's row"
    tree = Dev::Plan::BoardState.new
    rows.each do |ref_text, row_state, plan|
      tree.apply(state(ref_text, row_state, plan: plan, sub_plan: ref_text.start_with?("plans#")), own: true)
    end

    Expect
    tree.lull? == lull
    lines(tree, Dev::Plan::Board.new, paused: paused).fetch(-2) == footer

    Where
    label | rows | paused | lull | footer
    "a pass in flight reads driving" | [["demo#10", "running", "plans#1"], ["demo#11", "blocked", "plans#1"]] | false | false | "driving"
    "a node ready for the next pass is no lull" | [["demo#10", "built", "plans#1"], ["demo#11", "ready", "plans#1"]] | false | false | "driving"
    "PRs to merge and a failure, in the footer's order" | [["demo#12", "failed", "plans#1"], ["demo#10", "built", "plans#1"], ["demo#11", "built", "plans#1"]] | false | true | "driving — nothing ready: 2 PRs to merge, 1 failed"
    "every state it counts, the zero counts left out" | [["demo#10", "built", "plans#1"], ["demo#11", "failed", "plans#1"], ["demo#12", "held", "plans#1"], ["demo#13", "manual", "plans#1"], ["demo#14", "placeholder", "plans#1"], ["demo#15", "placeholder", "plans#1"], ["demo#16", "blocked", "plans#1"], ["demo#17", "done", "plans#1"]] | false | true | "driving — nothing ready: 1 PR to merge, 1 failed, 1 held, 1 manual, 2 placeholders, 1 blocked"
    "a sub-plan whose driver named its nodes counts through them" | [["plans#2", "blocked", "plans#1"], ["demo#21", "built", "plans#2"], ["demo#22", "held", "plans#2"]] | false | true | "driving — nothing ready: 1 PR to merge, 1 held"
    "a sub-plan whose driver has not is one row" | [["plans#2", "held", "plans#1"], ["demo#10", "blocked", "plans#1"]] | false | true | "driving — nothing ready: 1 held, 1 blocked"
    "every member done, the tally not yet in, reads driving" | [["demo#10", "done", "plans#1"], ["demo#11", "no_changes", "plans#1"]] | false | true | "driving"
    "no state yet reads driving" | [] | false | true | "driving"
    "the flag outranks the lull" | [["demo#10", "built", "plans#1"]] | true | true | "paused — nothing dispatched until b"
  end

  test "Key.parse: #{bytes.inspect} is #{key.inspect}" do
    Expect
    Dev::Plan::Key.parse(bytes) == key

    Where
    bytes   | key
    "\e[A"  | Key::Up
    "\eOA"  | Key::Up
    "\e[B"  | Key::Down
    "\e[C"  | Key::Right
    "\eOD"  | Key::Left
    "\r"    | Key::Enter
    "\n"    | Key::Enter
    " "     | Key::Space
    "\e"    | Key::Escape
    "q"     | Key::Quit
    "o"     | Key::Open
    "O"     | Key::OpenPullRequest
    "h"     | Key::Hold
    "r"     | Key::Resume
    "p"     | Key::Pause
    "b"     | Key::Build
    "l"     | Key::Log
    "x"     | nil
    "\e[Z"  | nil
  end

  # The findings, as the board keeps the stream's `check` events (dev#1226).
  test "a BoardState keeps the stream's check findings: a node's under its ref, the plan's and the graph's unplaced; a scope's next batch replaces its last whole" do
    Given "a first batch under the plan; then a second, one finding fewer, as a re-deriving driver would write it"
    tree = board_state(child: [])
    first = [
      check("failure", "depends on #demo#99, which is not a node of the plan", ref_text: "demo#10"),
      check("notice", "the PR is open", ref_text: "demo#10"),
      check("failure", "a cycle: demo#10 → demo#11 → demo#10"),
      check("notice", "plan has no milestone", ref_text: "plans#1"),
    ]
    second = [check("notice", "the PR is open", ref_text: "demo#10")]

    When
    first.each { |event| tree.apply(event, own: true) }
    after_first = [tree.findings.size, tree.failures, tree.findings_of(ref("demo#10")).map(&:message), tree.unplaced_findings.map(&:message)]
    tree.apply(parent_stream.fetch(0), own: true)
    second.each { |event| tree.apply(event, own: true) }

    Then
    after_first == [
      4, 2, ["depends on #demo#99, which is not a node of the plan", "the PR is open"],
      ["a cycle: demo#10 → demo#11 → demo#10", "plan has no milestone"],
    ]
    tree.findings.map(&:message) == ["the PR is open"]
    tree.failures == 0
    tree.findings_of(ref("demo#10")).fetch(0).glyph == "i"
    tree.unplaced_findings == []
  end

  test "a sub-plan driver's findings live under its own scope: its batch leaves the parent's standing" do
    Given
    tree = board_state
    tree.apply(check("failure", "orphan dependency", ref_text: "demo#10"), own: true)

    When
    tree.apply(check("notice", "a note of the sub-plan's", ref_text: "demo#21", plan: "plans#2"), own: false)

    Then
    tree.findings.map(&:message) == ["orphan dependency", "a note of the sub-plan's"]
    tree.failures == 1
  end

  test "findings are sublines under their rows, ✗ or i at the title column; the plan's and the graph's under the title; the title counts them (plans#133: rows, not a pane)" do
    Given
    stream = [
      state("demo#10", "blocked", plan: "plans#1", title: "Base", reason: "blocked by demo#9 (ready)"),
      state("demo#11", "ready", plan: "plans#1", title: "Next"),
    ]
    tree = board_state(parent: stream, child: [])
    tree.apply(check("failure", "depends on demo#99, which is not a node of the plan", ref_text: "demo#10"), own: true)
    tree.apply(check("notice", "its PR targets main", ref_text: "demo#11"), own: true)
    tree.apply(check("failure", "a cycle: demo#10 → demo#11 → demo#10"), own: true)
    tree.apply(check("notice", "no milestone", ref_text: "plans#1"), own: true)

    When
    drawn = lines(tree, Dev::Plan::Board.new, height: 11)
    narrow = lines(tree, Dev::Plan::Board.new, height: 11, width: 50)

    Then "the reason's subline first, the findings' after it; the unplaced ones take rows off the page"
    drawn == [
      "plans#1 · running · 20261223T100000Z-0001 · 4 findings (2 failures)",
      "  ✗ a cycle: demo#10 → demo#11 → demo#10",
      "  i plans#1 no milestone",
      "❯   ⛔ blocked     demo#10  Base",
      "                            ↳ blocked by demo#9 (ready)",
      "                            ✗ depends on demo#99, which is not a node of the plan",
      "    🟢 ready       demo#11  Next",
      "                            i its PR targets main",
      "",
      "driving",
      LEAF_KEYS,
    ]
    narrow.fetch(5) == "                            ✗ depends on demo#99,…"
    narrow.all? { |line| Dev::Plan::DisplayWidth.cells(line) <= 50 }
    renderer.entry_height(tree, Dev::Plan::Board.new.entries(tree).fetch(0)) == 3
    renderer.page_height(tree, 11) == 6
  end

  test "one finding reads singular: `1 finding (1 failure)`; none leaves the title alone" do
    Given
    tree = board_state(child: [])
    tree.apply(check("failure", "orphan dependency", ref_text: "demo#10"), own: true)

    Expect
    lines(tree, Dev::Plan::Board.new).fetch(0) == "plans#1 · running · 20261223T100000Z-0001 · 1 finding (1 failure)"
    lines(board_state(child: []), Dev::Plan::Board.new).fetch(0) == "plans#1 · running · 20261223T100000Z-0001"
  end

  # The keys line follows the focused row and the driver (dev#1226).
  test "the keys line: #{label}" do
    Given "one row in the named state — a sub-plan's, a built node's with its PR row focused — or none"
    stream = case row
    when nil then []
    when "sub-plan" then [state("plans#2", "running", plan: "plans#1", sub_plan: true, nodes: 2)]
    when "pr" then [state("demo#10", "built", plan: "plans#1", pull_request: pull_request(110, title: "PR"))]
    else [state("demo#10", row, plan: "plans#1")]
    end
    tree = board_state(parent: stream, child: [])
    focused = row == "pr" ? Dev::Plan::Board.new.press(Key::Down, tree) : Dev::Plan::Board.new

    Expect
    lines(tree, focused, status: status, paused: paused).fetch(-1) == keys

    Where
    label                                   | row        | status            | paused | keys
    "h on a node not held, p while driving" | "ready"    | Status::Running   | false  | LEAF_KEYS
    "r on a held row"                       | "held"     | Status::Running   | false  | "↑↓ move · ⏎ details · ← → fold · r resume · p pause · o open link · q detach"
    "r on a failed row"                     | "failed"   | Status::Running   | false  | "↑↓ move · ⏎ details · ← → fold · r resume · p pause · o open link · q detach"
    "b while paused"                        | "ready"    | Status::Running   | true   | "↑↓ move · ⏎ details · ← → fold · h hold · b build · o open link · q detach"
    "neither p nor b once the driver ended" | "ready"    | Status::Finished  | false  | "↑↓ move · ⏎ details · ← → fold · h hold · o open link · q detach"
    "nor for an abandoned one"              | "ready"    | Status::Abandoned | false  | "↑↓ move · ⏎ details · ← → fold · h hold · o open link · q detach"
    "Enter folds a sub-plan; h holds it"    | "sub-plan" | Status::Running   | false  | "↑↓ move · ⏎ fold · ← → fold · h hold · p pause · o open link · q detach"
    "a PR row: Enter opens, no mark"        | "pr"       | Status::Running   | false  | PULL_REQUEST_KEYS
    "no rows yet"                           | nil        | Status::Running   | false  | "↑↓ move · ⏎ details · ← → fold · p pause · o open link · q detach"
  end

  test "a notice takes the footer in place of the driver's state; the pressed flag the footer shows is the caller's, not the stream's" do
    Given
    tree = board_state(child: [])

    Expect
    lines(tree, Dev::Plan::Board.new, notice: "held demo#10").fetch(-2) == "held demo#10"
    lines(tree, Dev::Plan::Board.new, paused: true).fetch(-2) == "paused — nothing dispatched until b"
  end

  # The details view (dev#1226): one node whole.
  test "the details view: the node's state and reason, plan, PR with its standing, last run from the record, and findings in full; its keys" do
    Given "a built node with a PR and two findings, its run record as the driver wrote it"
    stream = [
      state("demo#10", "built", plan: "plans#1", title: "Base", reason: "its PR awaits review", pull_request: pull_request(110, title: "Base: the PR")),
    ]
    tree = board_state(parent: stream, child: [])
    tree.apply(check("failure", "depends on demo#99, which is not a node of the plan and will never be, the ref being in another org's repo", ref_text: "demo#10"), own: true)
    tree.apply(check("notice", "its PR targets main", ref_text: "demo#10"), own: true)
    run = Dev::Plan::BuildRecord::RunRecord.new(
      ref: ref("demo#10"), dispatch_id: "20261223T100000Z-0010", status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Success,
      exit_status: 0, pid: 4242, dispatched_at: Time.utc(2026, 12, 23, 10, 0, 0), ended_at: Time.utc(2026, 12, 23, 10, 5, 0),
      worktree: Pathname("/tmp/wt/10"), log: Pathname("/tmp/builds/0001/10.log"),
    )

    When
    drawn = renderer.details_lines(tree, tree.row(ref("demo#10")), run: run, from: PLANS, width: 100, height: 18)

    Then "a line wraps under its label, not cut as the board's rows are"
    drawn == [
      "demo#10  Base",
      "state:     🛠️ built — its PR awaits review",
      "plan:      plans#1",
      "pr:        ✋ mergeable  demo#110  Base: the PR — https://github.com/d3mlabs/demo/pull/110",
      "           mergeable: mergeable · checks: success · workflows patch: no",
      "run:       completed · success · exit 0 · local:20261223T100000Z-0010",
      "           dispatched 2026-12-23T10:00:00Z · ended 2026-12-23T10:05:00Z",
      "log:       /tmp/builds/0001/10.log",
      "worktree:  /tmp/wt/10",
      "findings:  2 findings (1 failure)",
      "  ✗ depends on demo#99, which is not a node of the plan and will never be, the ref being in another",
      "    org's repo",
      "  i its PR targets main",
      "",
      "",
      "",
      "",
      "l log · o open issue · O open PR · esc back · q detach",
    ]
  end

  test "the details of a 🧩 node say its workflow patch awaits an operator push (dev#1181)" do
    Given
    stream = [state("demo#10", "built", plan: "plans#1", title: "Base", pull_request: patched_pull_request(110, title: "Base: the PR"))]
    tree = board_state(parent: stream, child: [])

    Expect
    renderer.details_lines(tree, tree.row(ref("demo#10")), run: nil, from: PLANS, width: 140, height: 8)[3..4] == [
      "pr:        🧩 patch  demo#110  Base: the PR — workflow patch awaits an operator push — https://github.com/d3mlabs/demo/pull/110",
      "           mergeable: mergeable · checks: success · workflows patch: awaiting an operator push",
    ]
  end

  test "the details' `worktree:` reads the path a running pass's record names, `none — removed by the pass` for a completed run without one, and `none` for a queued run (dev#1234)" do
    Given "three records: a pass running in its worktree, one that ended with a PR and removed it, one still queued"
    stream = [
      state("demo#10", "running", plan: "plans#1", title: "Base", run: "local:20261223T100000Z-0010"),
      state("demo#11", "done", plan: "plans#1", title: "Done", pr: "https://github.com/d3mlabs/demo/pull/111"),
      state("demo#12", "queued", plan: "plans#1", title: "Queued"),
    ]
    tree = board_state(parent: stream, child: [])
    dispatched_at = Time.utc(2026, 12, 23, 10, 0, 0)
    running = Dev::Plan::BuildRecord::RunRecord.new(
      ref: ref("demo#10"), dispatch_id: "20261223T100000Z-0010", status: Dev::Plan::Run::Status::InProgress, outcome: nil, exit_status: nil, pid: 4242,
      dispatched_at: dispatched_at, ended_at: nil, worktree: Pathname("/tmp/wt/10"), log: Pathname("/tmp/builds/0001/10.log"),
    )
    removed = Dev::Plan::BuildRecord::RunRecord.new(
      ref: ref("demo#11"), dispatch_id: "20261223T100000Z-0011", status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Success,
      exit_status: 0, pid: 4243, dispatched_at: dispatched_at, ended_at: Time.utc(2026, 12, 23, 10, 5, 0), worktree: nil, log: Pathname("/tmp/builds/0001/11.log"),
    )
    queued = Dev::Plan::BuildRecord::RunRecord.new(
      ref: ref("demo#12"), dispatch_id: "20261223T100000Z-0012", status: Dev::Plan::Run::Status::Queued, outcome: nil, exit_status: nil, pid: nil,
      dispatched_at: dispatched_at, ended_at: nil, worktree: nil, log: nil,
    )

    When
    worktree_line = ->(text, run) { renderer.details_lines(tree, tree.row(ref(text)), run: run, from: PLANS, width: 100, height: 12).grep(/^worktree:/) }

    Then
    worktree_line.call("demo#10", running) == ["worktree:  /tmp/wt/10"]
    worktree_line.call("demo#11", removed) == ["worktree:  none — removed by the pass"]
    worktree_line.call("demo#12", queued) == ["worktree:  none"]
  end

  test "the details of a node without a PR, a run record or findings say `none`, name the stream's run, and offer no `O`; a merged PR is its link alone" do
    Given
    stream = [
      state("demo#10", "running", plan: "plans#1", title: "Base", run: "https://github.com/d3mlabs/demo/actions/runs/777"),
      state("demo#11", "done", plan: "plans#1", title: "Done", pr: "https://github.com/d3mlabs/demo/pull/111"),
    ]
    tree = board_state(parent: stream, child: [])

    When
    running = renderer.details_lines(tree, tree.row(ref("demo#10")), run: nil, from: PLANS, notice: "a notice", width: 80, height: 8)
    done = renderer.details_lines(tree, tree.row(ref("demo#11")), run: nil, from: PLANS, width: 80, height: 8)

    Then
    running == [
      "demo#10  Base",
      "state:     ⏳ running",
      "plan:      plans#1",
      "pr:        none",
      "run:       https://github.com/d3mlabs/demo/actions/runs/777",
      "findings:  none",
      "a notice",
      "l log · o open issue · esc back · q detach",
    ]
    done[3..4] == ["pr:        https://github.com/d3mlabs/demo/pull/111", "run:       none"]
    done.fetch(-1) == "l log · o open issue · O open PR · esc back · q detach"
  end

  # A process standing for a record's driver: alive while the sitting
  # lasts, ended by the interrupt a `q` with nothing in flight sends
  # (dev#1227) and reaped as it ends, so the record reads gone after —
  # never the test process, which that interrupt would end. What a test
  # leaves alive, `teardown` ends.
  def stand_in_driver
    pid = spawn("sleep", "60")
    Process.detach(pid)
    (@stand_ins ||= []) << pid
    pid
  end

  def teardown
    (@stand_ins || []).each { |pid| end_stand_in(pid) }
  end

  def end_stand_in(pid)
    Process.kill("TERM", pid)
  rescue Errno::ESRCH
    nil
  end

  # A session over real record files under `dir`: the parent's record
  # holding `parent_stream` and, as `child`, the sub-plan driver's under
  # the dispatch id the parent's stream names. The parent's driver is a
  # stand-in process unless the test names one.
  # The acts the keys go through (dev#1278), over the label store given — an empty one by default.
  def acts(issues = FakeLabelStore.new)
    Dev::Plan::BoardActs.new(issues: issues)
  end

  def records_of(dir, parent: parent_stream, child: child_stream, pid: stand_in_driver)
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir) / "builds")
    facts = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("plans#1"), pid: pid, command: "dev plan build #{PLANS}#1 --local", started_at: Time.now, checkout: Pathname(dir),
    )
    record = records.create(id: "20261223T100000Z-0001", driver: facts)
    parent.each { |event| record.stream_path.open("a") { |stream| stream.write("#{JSON.generate(event)}\n") } }
    if child
      sub = records.create(id: "20261223T100000Z-0002", driver: Dev::Plan::BuildRecord::Driver.new(
        ref: ref("plans#2"), pid: Process.pid, command: "dev plan build #{PLANS}#2 --local", started_at: Time.now, checkout: Pathname(dir),
      ))
      child.each { |event| sub.stream_path.open("a") { |stream| stream.write("#{JSON.generate(event)}\n") } }
      sub.log_path(22).write("second pass begins\nstill going\n")
    end
    [records, record]
  end

  test "a session tails the parent's stream and the sub-plan driver's by dispatch id, Enter on a leaf opens its details, l its log from the right record, Esc returns twice, o opens the page, q detaches naming `dev plan watch`" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir)
    ui = RecordingUi.new
    keys = [
      Key::Down, Key::Down, Key::Right, Key::Down, Key::Down, Key::Down, Key::Enter, Key::Log, nil, Key::Escape, Key::Escape,
      Key::Up, Key::Open, Key::Up, Key::Open, Key::Quit,
    ]
    screen = FakeScreen.new(keys: keys, size: [12, 120])
    session = Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: ui, poll_interval: 0.01)

    When
    outcome = session.run

    Then "the frames: the collapsed board, the expanded one with the child's rows, demo#22's details, the log view following its log, " \
         "the details again, the board again; `o` on a PR row opens the PR, on a node row the issue (dev#1180); the screen restored"
    outcome == Dev::Plan::BoardSession::Outcome::Detached
    screen.opened == 1
    !screen.open?
    screen.frames.size == keys.size
    screen.frames.fetch(0).fetch(2) == "      ✋ mergeable   demo#110  Base: the PR — https://github.com/d3mlabs/demo/pull/110"
    screen.frames.fetch(0).fetch(3) == "  ▸ ⏳ running     plans#2   Sub-plan — 1 of 2 — local:20261223T100000Z-0002"
    screen.frames.fetch(3).fetch(4) == "      🛠️ built       demo#21   First of sub"
    screen.frames.fetch(3).fetch(5) == "        ✋ mergeable   demo#121  First: the PR — https://github.com/d3mlabs/demo/pull/121"
    screen.frames.fetch(7)[0..5] == [
      "demo#22  Second of sub",
      "state:     ⏳ running",
      "plan:      plans#2",
      "pr:        none",
      "run:       local:20261223T100100Z-0022",
      "findings:  none",
    ]
    screen.frames.fetch(7).fetch(-1) == "l log · o open issue · esc back · q detach"
    screen.frames.fetch(8).size == 12
    screen.frames.fetch(8).fetch(0) == Dev::Plan::DisplayWidth.fit("demo#22  Second of sub — #{Pathname(dir) / "builds" / "20261223T100000Z-0002" / "22.log"}", 120)
    screen.frames.fetch(8)[1..-2] == ["second pass begins", "still going", "", "", "", "", "", "", "", ""]
    screen.frames.fetch(8).fetch(-1) == LOG_KEYS
    screen.frames.fetch(9) == screen.frames.fetch(8)
    screen.frames.fetch(10) == screen.frames.fetch(7)
    screen.frames.fetch(11).fetch(6).start_with?("❯     ⏳ running     demo#22")
    screen.frames.fetch(12).fetch(5).start_with?("❯       ✋ mergeable   demo#121")
    screen.frames.fetch(14).fetch(4).start_with?("❯     🛠️ built       demo#21")
    screen.urls == ["https://github.com/d3mlabs/demo/pull/121", "https://github.com/d3mlabs/demo/issues/21"]
    ui.rows == [[:note, "{{i}} detached — the driver keeps building; `dev plan watch #{PLANS}#1` re-attaches, `dev plan watch` lists this machine's builds.", 0]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "in the details view, o opens the issue and O the PR; O on a node without one says so on the footer; a run's own page stands in for the log (dev#1213)" do
    Given "a built node with a PR, a running one whose run is the forge's"
    dir = Dir.mktmpdir("dev-plan-board-")
    run_url = "https://github.com/d3mlabs/demo/actions/runs/777"
    stream = [
      state("demo#10", "built", plan: "plans#1", title: "Base", pull_request: pull_request(110, title: "Base: the PR")),
      state("demo#11", "running", plan: "plans#1", title: "Next", run: run_url),
    ]
    records, record = records_of(dir, parent: stream, child: nil)
    keys = [Key::Enter, Key::Open, Key::OpenPullRequest, Key::Escape, Key::Down, Key::Down, Key::Enter, Key::OpenPullRequest, Key::Log, Key::Quit]
    screen = FakeScreen.new(keys: keys, size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.urls == ["https://github.com/d3mlabs/demo/issues/10", "https://github.com/d3mlabs/demo/pull/110", run_url]
    screen.frames.fetch(1).fetch(-1) == "l log · o open issue · O open PR · esc back · q detach"
    screen.frames.fetch(4).fetch(-1) == LEAF_KEYS
    screen.frames.fetch(8).fetch(-2) == "demo#11 has no PR"
    screen.frames.fetch(9).fetch(-2) == ""
    screen.frames.fetch(9).fetch(0) == "demo#11  Next"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The board's acts (dev#1226): the store's writes and the record's flag.
  test "h puts `held` on the focused node through the store and says so on the footer until the next key; the row follows the stream, not the key" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base")], child: nil)
    issues = FakeLabelStore.new
    screen = FakeScreen.new(keys: [Key::Hold, nil, Key::Down, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts(issues), ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    issues.writes == [[:add, "#{REPO}#10", ["held"]]]
    screen.frames.fetch(1).fetch(-2) == "held demo#10 — the row follows at the driver's next pass"
    screen.frames.fetch(2).fetch(-2) == "held demo#10 — the row follows at the driver's next pass"
    screen.frames.fetch(3).fetch(-2) == "driving"
    screen.frames.fetch(3).fetch(1) == "❯   🟢 ready       demo#10  Base"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "r takes every mark the node carries off it — #{label}" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, parent: [state("demo#10", row_state, plan: "plans#1", title: "Base")], child: nil)
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried)
    screen = FakeScreen.new(keys: [Key::Resume, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts(issues), ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    issues.writes == removed.map { |name| [:remove, "#{REPO}#10", name] }
    issues.labels(ref("demo#10")) == left
    screen.frames.fetch(1).fetch(-2) == footer

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                   | row_state | carried             | removed            | left     | footer
    "held"                  | "held"    | ["held", "ai"]      | ["held"]           | ["ai"]   | "resumed demo#10 — lifted held; the row follows at the driver's next pass"
    "failed"                | "failed"  | ["failed"]          | ["failed"]         | []       | "resumed demo#10 — cleared failed; the row follows at the driver's next pass"
    "held and failed"       | "failed"  | ["failed", "held"]  | ["held", "failed"] | []       | "resumed demo#10 — lifted held and cleared failed; the row follows at the driver's next pass"
    "neither: no write"     | "ready"   | ["ai"]              | []                 | ["ai"]   | "demo#10 is neither held nor failed"
  end

  test "a refused label write is the footer's line for the redraw, never a crash: #{label}" do
    Given "a store in the posture, the row drawn held by the stream whatever the labels say"
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, parent: [state("demo#10", "held", plan: "plans#1", title: "Base")], child: nil)
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried)
    posture.call(issues)
    screen = FakeScreen.new(keys: [key, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts(issues), ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.frames.fetch(1).fetch(-2) == footer
    screen.frames.fetch(1).fetch(1) == "❯   ⏸️ held        demo#10  Base"

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                           | key         | carried  | posture                     | footer
    "gh refuses the hold"           | Key::Hold   | []       | ->(store) { store.refuse! } | "demo#10 could not be held — gh api repos/d3mlabs/demo/issues/10/labels failed (POST): HTTP 403"
    "gh refuses the resume"         | Key::Resume | ["held"] | ->(store) { store.refuse! } | "demo#10 could not be resumed — gh api repos/d3mlabs/demo/issues/10/labels failed (DELETE): HTTP 403"
    "the readback still carries it" | Key::Resume | ["held"] | ->(store) { store.stick! }  | "demo#10 still carries `held` after the write"
    "the hold's readback lacks it"  | Key::Hold   | []       | ->(store) { store.stick! }  | "demo#10 does not carry `held` after the write"
  end

  test "h on a node already held writes nothing and says so: one implementation with `dev plan hold` (dev#1278)" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, parent: [state("demo#10", "held", plan: "plans#1", title: "Base")], child: nil)
    issues = FakeLabelStore.new.seed(ref("demo#10"), "held")
    screen = FakeScreen.new(keys: [Key::Hold, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts(issues), ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    issues.writes == []
    screen.frames.fetch(1).fetch(-2) == "demo#10 is already held"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "h and r on a PR row write nothing" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, child: nil)
    issues = FakeLabelStore.new
    screen = FakeScreen.new(keys: [Key::Down, Key::Hold, Key::Resume, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts(issues), ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    issues.writes == []
    screen.last_frame.fetch(-1) == PULL_REQUEST_KEYS

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "p sets the record's flag and the footer reads paused at once; b lifts it; the stream's `pause` event then confirms what the key set" do
    Given "a driver that has said it drives; the stream confirms each press on the next tick, as a pass would"
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base"), pause_event(false)], child: nil)
    confirm = lambda { |_screen|
      record.append(Dev::Plan::BuildEvent::Paused.new(plan: "#{PLANS}#1", paused: record.paused?))
      nil
    }
    screen = FakeScreen.new(keys: [Key::Pause, confirm, Key::Build, confirm, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.frames.fetch(1).fetch(-2) == "paused — nothing dispatched until b"
    screen.frames.fetch(1).fetch(-1) == "↑↓ move · ⏎ details · ← → fold · h hold · b build · o open link · q detach"
    screen.frames.fetch(2).fetch(-2) == "paused — nothing dispatched until b"
    screen.frames.fetch(3).fetch(-2) == "driving"
    screen.frames.fetch(3).fetch(-1) == LEAF_KEYS
    screen.frames.fetch(4).fetch(-2) == "driving"
    !record.paused?
    records.record("20261223T100000Z-0001").events_after(0).fetch(0).select { |event| event["event"] == "pause" }.map { |event| event["paused"] } == [false, true, false]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "b with a failure finding standing is refused: the footer counts the failures and points at the ✗ rows; the flag stays" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    stream = [
      check("failure", "depends on demo#99, which is not a node of the plan", ref_text: "demo#10"),
      check("failure", "a cycle: demo#10 → demo#11 → demo#10"),
      state("demo#10", "ready", plan: "plans#1", title: "Base"),
      pause_event(true),
    ]
    records, record = records_of(dir, parent: stream, child: nil)
    record.pause
    screen = FakeScreen.new(keys: [Key::Build, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.frames.fetch(1).fetch(-2) == "cannot build — 2 failures, ✗ rows"
    screen.frames.fetch(1).fetch(0) == "plans#1 · running · 20261223T100000Z-0001 · 2 findings (2 failures)"
    record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a record write whose readback disagrees is the footer's line, the flag as the stream says it: b on a flag the removal cannot take (dev#1278)" do
    Given "a paused driver whose flag is a directory: the removal leaves it"
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base"), pause_event(true)], child: nil)
    record.paused_path.mkpath
    screen = FakeScreen.new(keys: [Key::Build, nil, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: RecordingUi.new, poll_interval: 0.01).run

    Then "the refusal is the footer until the next key; the keys line still offers b, the flag standing"
    screen.frames.fetch(1).fetch(-2) == "the driver of plans#1 is still paused after the write"
    screen.frames.fetch(2).fetch(-2) == "the driver of plans#1 is still paused after the write"
    screen.frames.fetch(2).fetch(-1) == "↑↓ move · ⏎ details · ← → fold · h hold · b build · o open link · q detach"
    record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "b with one failure reads singular" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    stream = [check("failure", "orphan dependency", ref_text: "demo#10"), state("demo#10", "ready", plan: "plans#1", title: "Base")]
    records, record = records_of(dir, parent: stream, child: nil)
    screen = FakeScreen.new(keys: [Key::Build, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.frames.fetch(1).fetch(-2) == "cannot build — 1 failure, ✗ rows"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "l in the details of a leaf whose run is GitHub's — a dispatched driver's node — opens the run's page, the details staying: there is no local log to view (dev#1213)" do
    Given "a dispatched driver's record: its node's run a GitHub URL, no log beside it"
    dir = Dir.mktmpdir("dev-plan-board-")
    run_url = "https://github.com/d3mlabs/demo/actions/runs/777"
    stream = [state("demo#10", "running", plan: "plans#1", title: "Base", run: run_url)]
    records, record = records_of(dir, parent: stream, child: nil)
    screen = FakeScreen.new(keys: [Key::Enter, Key::Log, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.urls == [run_url]
    screen.frames.fetch(0).fetch(1) == "❯   ⏳ running     demo#10  Base — #{run_url}"
    screen.last_frame.fetch(-1) == "l log · o open issue · esc back · q detach"
    screen.last_frame.fetch(4) == "run:       #{run_url}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "Enter on a sub-plan row folds it, opening nothing" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir)
    screen = FakeScreen.new(keys: [Key::Down, Key::Down, Key::Enter, Key::Enter, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.frames.fetch(3).fetch(3) == "❯ ▾ ⏳ running     plans#2   Sub-plan — 1 of 2 — local:20261223T100000Z-0002"
    screen.frames.fetch(3).fetch(4) == "      🛠️ built       demo#21   First of sub"
    screen.frames.fetch(4).fetch(3) == "❯ ▸ ⏳ running     plans#2   Sub-plan — 1 of 2 — local:20261223T100000Z-0002"
    screen.urls == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "Enter on a PR row opens no log: the board stays, the PR row focused, the PR's page opened" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, child: nil)
    screen = FakeScreen.new(keys: [Key::Down, Key::Enter, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.last_frame.fetch(-1) == PULL_REQUEST_KEYS
    screen.last_frame.fetch(2).start_with?("❯     ✋ mergeable   demo#110")
    screen.urls == ["https://github.com/d3mlabs/demo/pull/110"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "on a 🧩 row, Enter opens the comment holding the patch and o the PR (dev#1181)" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    stream = [state("demo#10", "built", plan: "plans#1", title: "Base", pull_request: patched_pull_request(110, title: "Base: the PR"))]
    records, record = records_of(dir, parent: stream, child: nil)
    screen = FakeScreen.new(keys: [Key::Down, Key::Enter, Key::Open, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.last_frame.fetch(2).start_with?("❯     🧩 patch       demo#110")
    screen.urls == ["https://github.com/d3mlabs/demo/issues/10#issuecomment-77", "https://github.com/d3mlabs/demo/pull/110"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a session over a finished build shows the tally as footer and says nothing on q; one whose driver is gone reads abandoned; a sub-plan whose driver has not started stays collapsed" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, parent: parent_stream + [tally(built: ["demo#10"])], child: nil)
    ui = RecordingUi.new
    screen = FakeScreen.new(keys: [Key::Down, Key::Down, Key::Right, Key::Quit])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: ui, poll_interval: 0.01).run

    Then
    screen.last_frame.fetch(0) == "plans#1 · finished · 20261223T100000Z-0001"
    screen.last_frame.fetch(-2) == "tally — built: demo#10"
    screen.last_frame.fetch(3) == "❯ ▸ ⏳ running     plans#2   Sub-plan — 0 of 3 — local:20261223T100000Z-0002"
    screen.last_frame.none? { |line| line.include?("demo#21") || line.include?("demo#22") }
    ui.rows == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a session over a build whose driver died without a tally reads abandoned, and says so where the tally would be" do
    Given "a record whose driver's pid is one that has exited"
    dir = Dir.mktmpdir("dev-plan-board-")
    dead_pid = spawn("true").tap { |pid| Process.wait(pid) }
    records, record = records_of(dir, child: nil, pid: dead_pid)
    screen = FakeScreen.new(keys: [Key::Quit])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.last_frame.fetch(0) == "plans#1 · abandoned · 20261223T100000Z-0001"
    screen.last_frame.fetch(-2) == "abandoned — the driver died without a tally"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "q in the log view detaches as it does on the board" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir)
    ui = RecordingUi.new
    screen = FakeScreen.new(keys: [Key::Down, Key::Down, Key::Right, Key::Down, Key::Down, Key::Down, Key::Enter, Key::Log, Key::Quit], size: [12, 120])

    When
    outcome = Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: ui, poll_interval: 0.01).run

    Then
    outcome == Dev::Plan::BoardSession::Outcome::Detached
    screen.last_frame.fetch(-1) == LOG_KEYS
    ui.rows.size == 1

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a sitting told the driver ended leaves on that tick, the tally ingested and no key pressed, saying nothing: how the watcher leaves the board to print it (dev#1161)" do
    Given "a stream whose tally lands on the third tick, and an `ended` that answers once it has"
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, child: nil)
    ui = RecordingUi.new
    ticks = 0
    screen = FakeScreen.new(then: lambda { |_screen|
      ticks += 1
      record.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{PLANS}#1", states: { ref("demo#10") => Dev::Plan::State::Built })) if ticks == 3
      nil
    })
    ended = -> { !record.tally.nil? }
    session = Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: ui, ended: ended, poll_interval: 0.01)

    When
    outcome = session.run

    Then
    outcome == Dev::Plan::BoardSession::Outcome::Ended
    !screen.open?
    screen.last_frame.fetch(0) == "plans#1 · finished · 20261223T100000Z-0001"
    screen.last_frame.fetch(-2) == "tally — built: demo#10"
    ui.rows == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The `q` rule (dev#1227): with nothing in flight, `q` stops the driver
  # as `dev plan stop` would and stays for its tally.
  test "q with nothing in flight stops the driver: the interrupt sent, the keys waiting, the board held to the tally and the tally said on the terminal given back" do
    Given "a driver standing in as the real one's stop path — the interrupt lands its tally on the stream and ends it — and keys after q that would write"
    dir = Dir.mktmpdir("dev-plan-board-")
    stream = Pathname(dir) / "builds" / "20261223T100000Z-0001" / Dev::Plan::BuildRecord::STREAM_FILE
    armed = Pathname(dir) / "armed"
    driver = spawn(RbConfig.ruby, "-e", <<~RUBY, stream.to_s, JSON.generate(tally(built: ["demo#10"])), armed.to_s)
      stream, tally, armed = ARGV
      trap("INT") do
        File.open(stream, "a") { |file| file.puts(tally) }
        exit 0
      end
      File.write(armed, "")
      sleep
    RUBY
    Process.detach(driver)
    # The interrupt must find the stop path in place: a child still starting would die without a word.
    sleep(0.02) until armed.file?
    records, record = records_of(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base")], child: nil, pid: driver)
    issues = FakeLabelStore.new
    ui = RecordingUi.new
    screen = FakeScreen.new(keys: [Key::Quit, Key::Hold, Key::Build, Key::Hold], size: [12, 120])

    When
    outcome = Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts(issues), ui: ui, poll_interval: 0.01).run

    Then "stopped; the frame after q says so on the footer; nothing pressed after q reached the store or the flag; the tally is the one line"
    outcome == Dev::Plan::BoardSession::Outcome::Stopped
    !screen.open?
    screen.frames.fetch(1).fetch(-2) == "stopping the driver — nothing in flight; its tally follows"
    screen.last_frame.fetch(0) == "plans#1 · finished · 20261223T100000Z-0001"
    issues.writes == []
    !record.paused?
    record.tally.fetch("built") == ["#{REPO}#10"]
    ui.rows == [[:note, "tally — built: demo#10", 0]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "q with nothing in flight over a driver that dies without a tally ends the sitting as stopped, naming the log" do
    Given "a stand-in driver the interrupt ends without a word"
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base")], child: nil)
    ui = RecordingUi.new
    screen = FakeScreen.new(keys: [Key::Quit], size: [12, 120])

    When
    outcome = Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: ui, poll_interval: 0.01).run

    Then
    outcome == Dev::Plan::BoardSession::Outcome::Stopped
    !record.alive?
    ui.rows == [[:note, "{{x}} the driver of #{PLANS}#1 ended without a tally — its log: #{record.driver_log_path}", 0]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "q whose interrupt finds the driver already gone — ended between the look and the signal — reads it gone on the next tick, never a crash" do
    Given "a stand-in the interrupt misses (the signal's answer is no such process), and a tick after q on which it is gone"
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base")], child: nil)
    Dev::Plan::DriverProcess.stubs(:interrupt).with(record.driver.pid).raises(Errno::ESRCH)
    ui = RecordingUi.new
    screen = FakeScreen.new(keys: [Key::Quit], size: [12, 120], then: lambda { |_screen|
      end_stand_in(record.driver.pid)
      nil
    })

    When
    outcome = Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: ui, poll_interval: 0.01).run

    Then
    outcome == Dev::Plan::BoardSession::Outcome::Stopped
    ui.rows == [[:note, "{{x}} the driver of #{PLANS}#1 ended without a tally — its log: #{record.driver_log_path}", 0]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "q stops nothing and detaches when #{label}: the driver is left as it was" do
    Given "demo#10's row in the state named, the tally after it when the build is over, the driver alive or gone"
    dir = Dir.mktmpdir("dev-plan-board-")
    driver = alive ? stand_in_driver : spawn("true").tap { |pid| Process.wait(pid) }
    stream = [state("demo#10", row_state, plan: "plans#1", title: "Base"), (tally(built: ["demo#10"]) if over)].compact
    records, record = records_of(dir, parent: stream, child: nil, pid: driver)
    ui = RecordingUi.new
    screen = FakeScreen.new(keys: [Key::Quit], size: [12, 120])

    When
    outcome = Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, acts: acts, ui: ui, poll_interval: 0.01).run

    Then
    outcome == Dev::Plan::BoardSession::Outcome::Detached
    record.alive? == alive
    ui.rows.map { |kind, _text, _depth| kind } == (said ? [:note] : [])

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                          | row_state | over  | alive | said
    "a pass is in flight"          | "running" | false | true  | true
    "a pass is queued"             | "queued"  | false | true  | true
    "the build is over"            | "built"   | true  | true  | false
    "the driver is already gone"   | "ready"   | false | false | true
  end
end
