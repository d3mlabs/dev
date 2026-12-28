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

  def lines(board_state, board, width: 100, height: 10, status: Status::Running)
    renderer.lines(board_state, board, from: PLANS, title: "plans#1 · running · 20261223T100000Z-0001", status: status, width: width, height: height)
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
      "↑↓ move · ⏎ open · ← → fold · o open link · q detach",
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
    heights = ->(entry) { renderer.entry_height(entry) }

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
      ["demo#10  Base — /tmp/10.log", "(no output yet)", "", "", "esc back to the board · q detach"]
    renderer.log_lines(title: "t", text: "one\ntwo\nthree\rthree!\nfour\n", width: 40, height: 5) == ["t", "three!", "four", "", "esc back to the board · q detach"]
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

  test "the footer names the driver's execution state off its `pause` events: paused until the flag lifts, driving otherwise; a child driver's flag is its own (dev#1225)" do
    Given "a driver that said it is paused; one that said so then lifted it; one whose sub-plan's driver is paused; one that never said"
    pause = { "schema" => "dev-plan-build/1", "event" => "pause", "plan" => "#{PLANS}#1", "paused" => true }
    drive = pause.merge("paused" => false)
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
    "x"     | nil
    "\e[Z"  | nil
  end

  # A session over real record files under `dir`: the parent's record
  # holding `parent_stream` and, as `child`, the sub-plan driver's under
  # the dispatch id the parent's stream names.
  def records_of(dir, parent: parent_stream, child: child_stream, pid: Process.pid)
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

  test "a session tails the parent's stream and the sub-plan driver's by dispatch id, Enter on a leaf opens its log from the right record, Esc returns, o opens the page, q detaches naming `dev plan watch`" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir)
    ui = RecordingUi.new
    keys = [
      Key::Down, Key::Down, Key::Right, Key::Down, Key::Down, Key::Down, Key::Enter, nil, Key::Escape,
      Key::Up, Key::Open, Key::Up, Key::Open, Key::Quit,
    ]
    screen = FakeScreen.new(keys: keys, size: [12, 120])
    session = Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, ui: ui, poll_interval: 0.01)

    When
    outcome = session.run

    Then "the frames: the collapsed board, the expanded one with the child's rows, the log view following demo#22's log, the board again; " \
         "`o` on a PR row opens the PR, on a node row the issue (dev#1180); the screen restored"
    outcome == Dev::Plan::BoardSession::Outcome::Detached
    screen.opened == 1
    !screen.open?
    screen.frames.size == keys.size
    screen.frames.fetch(0).fetch(2) == "      ✋ mergeable   demo#110  Base: the PR — https://github.com/d3mlabs/demo/pull/110"
    screen.frames.fetch(0).fetch(3) == "  ▸ ⏳ running     plans#2   Sub-plan — 1 of 2 — local:20261223T100000Z-0002"
    screen.frames.fetch(3).fetch(4) == "      🛠️ built       demo#21   First of sub"
    screen.frames.fetch(3).fetch(5) == "        ✋ mergeable   demo#121  First: the PR — https://github.com/d3mlabs/demo/pull/121"
    screen.frames.fetch(7).size == 12
    screen.frames.fetch(7).fetch(0) == Dev::Plan::DisplayWidth.fit("demo#22  Second of sub — #{Pathname(dir) / "builds" / "20261223T100000Z-0002" / "22.log"}", 120)
    screen.frames.fetch(7)[1..-2] == ["second pass begins", "still going", "", "", "", "", "", "", "", ""]
    screen.frames.fetch(7).fetch(-1) == "esc back to the board · q detach"
    screen.frames.fetch(8) == screen.frames.fetch(7)
    screen.frames.fetch(9).fetch(6).start_with?("❯     ⏳ running     demo#22")
    screen.frames.fetch(10).fetch(5).start_with?("❯       ✋ mergeable   demo#121")
    screen.frames.fetch(12).fetch(4).start_with?("❯     🛠️ built       demo#21")
    screen.urls == ["https://github.com/d3mlabs/demo/pull/121", "https://github.com/d3mlabs/demo/issues/21"]
    ui.rows == [[:note, "{{i}} detached — the driver keeps building; `dev plan watch #{PLANS}#1` re-attaches, `dev plan watch` lists this machine's builds.", 0]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "Enter on a leaf whose run is GitHub's — a dispatched driver's node — opens the run's page, the board staying: there is no local log to view (dev#1213)" do
    Given "a dispatched driver's record: its node's run a GitHub URL, no log beside it"
    dir = Dir.mktmpdir("dev-plan-board-")
    run_url = "https://github.com/d3mlabs/demo/actions/runs/777"
    stream = [state("demo#10", "running", plan: "plans#1", title: "Base", run: run_url)]
    records, record = records_of(dir, parent: stream, child: nil)
    screen = FakeScreen.new(keys: [Key::Enter, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.urls == [run_url]
    screen.last_frame.fetch(-1) == "↑↓ move · ⏎ open · ← → fold · o open link · q detach"
    screen.last_frame.fetch(1) == "❯   ⏳ running     demo#10  Base — #{run_url}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "Enter on a sub-plan row folds it, opening nothing" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir)
    screen = FakeScreen.new(keys: [Key::Down, Key::Down, Key::Enter, Key::Enter, Key::Quit], size: [12, 120])

    When
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, ui: RecordingUi.new, poll_interval: 0.01).run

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
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, ui: RecordingUi.new, poll_interval: 0.01).run

    Then
    screen.last_frame.fetch(-1) == "↑↓ move · ⏎ open · ← → fold · o open link · q detach"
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
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, ui: RecordingUi.new, poll_interval: 0.01).run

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
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, ui: ui, poll_interval: 0.01).run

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
    Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, ui: RecordingUi.new, poll_interval: 0.01).run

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
    screen = FakeScreen.new(keys: [Key::Down, Key::Down, Key::Right, Key::Down, Key::Down, Key::Down, Key::Enter, Key::Quit], size: [12, 120])

    When
    outcome = Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, ui: ui, poll_interval: 0.01).run

    Then
    outcome == Dev::Plan::BoardSession::Outcome::Detached
    screen.last_frame.fetch(-1) == "esc back to the board · q detach"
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
    session = Dev::Plan::BoardSession.new(screen: screen, records: records, record: record, ui: ui, ended: ended, poll_interval: 0.01)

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
end
