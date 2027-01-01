# typed: false
# frozen_string_literal: true

require "json"
require "pathname"
require "test_helper"
require "dev/plan"
require "support/board_stream_fixtures"
require "support/fake_plan_executor"
require "support/fake_plan_issues"
require "support/fake_plan_store"

# The board's lines as pure functions (dev#1155, plans#135): a recorded
# stream into a StreamFacts, its rows the BoardModel a board without
# pulled files draws (dev#1280), a position on it in a Board, the Frame
# the FrameComposer makes of them — the words — and the lines
# BoardRenderer lays out of the Frame at a width and height; no
# terminal, no presenter.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BoardRendererTest < Minitest::Test
  include BoardStreamFixtures

  Key = Dev::Plan::Key
  Status = Dev::Plan::BuildRecord::Status
  Frame = Dev::Plan::Frame

  def renderer
    Dev::Plan::BoardRenderer.new
  end

  def composer
    Dev::Plan::FrameComposer.new(ref: ref("plans#1"), id: PARENT_ID)
  end

  # @return [Dev::Plan::BoardModel] the rows as the stream last described them
  def model_of(stream)
    Dev::Plan::BoardModel.new(rows: stream.rows)
  end

  def lines(stream, board, width: 120, height: 10, status: Status::Running, paused: stream.paused?, notice: nil)
    renderer.lines(composer.board(model_of(stream), stream, board, status: status, paused: paused, notice: notice, width: width, height: height))
  end

  def details_lines(stream, row, run:, width:, height:, notice: nil)
    renderer.lines(composer.details(stream, row, run: run, notice: notice, width: width, height: height))
  end

  # The board's keys line on a leaf row that is not held, the driver driving.
  LEAF_KEYS = "↑↓ move · ⏎ details · ← → fold · h hold · a assign · u release · p pause · f refresh · o open link · q detach"
  PULL_REQUEST_KEYS = "↑↓ move · ⏎ open · ← → fold · p pause · f refresh · o open link · q detach"
  LOG_KEYS = "esc back · q detach"

  test "the renderer lays a Frame out as lines: the title, the body padded to the height, the footer, the keys — the page cut from the rows by the scroll, each line cut to the width" do
    Given "a frame of four rows scrolled by one, on a screen with two lines for them"
    row = lambda do |ref, driver: "bob", depth: 0, focused: false, fold: Frame::Fold::Leaf, sublines: []|
      Frame::Row.new(mark: Dev::Plan::State::Ready, driver: driver, ref: ref, caption: "A title that runs on", depth: depth, focused: focused, fold: fold, sublines: sublines)
    end
    frame = Frame.new(
      screen: Frame::Screen::Board, title: "the title", footer: "the footer", keys: "the keys", width: 46, height: 5,
      rows: [
        row.call("demo#1", driver: "operator"), row.call("plans#2", fold: Frame::Fold::Expanded),
        row.call("demo#21", depth: 1, focused: true, sublines: ["↳ a reason"]), row.call("demo#3"),
      ],
      scroll: 1,
    )

    Expect "the driver and ref columns as wide as the widest of every row, on the page or off it; the focused row's subline is cut by the body's height"
    renderer.lines(frame) == [
      "the title",
      "  ▾ 🟢 ready       bob       plans#2  A title…",
      "❯     🟢 ready       bob       demo#21  A tit…",
      "the footer",
      "the keys",
    ]
    renderer.lines(frame).all? { |line| Dev::Plan::DisplayWidth.cells(line) <= 46 }
    frame.page.map(&:ref) == ["plans#2", "demo#21"]
    frame.body_height == 2
    Frame.page_height(5, notes: 1) == 1
    Frame.page_height(2, notes: 0) == 1
  end

  # plans#139, *the driver is a column, not a state* (dev#1383): a row
  # the board's driver does not drive is drawn dim — every line of it,
  # the dim put on after the cut so the codes never count as cells.
  test "a dimmed row is drawn between the dim codes, its sublines with it, after the line is cut to the width" do
    Given
    theirs = Frame::Row.new(
      mark: Dev::Plan::State::Ready, driver: "alice", ref: "demo#1", caption: "A title that runs on and on", depth: 0, focused: true, dimmed: true,
      sublines: ["↳ a reason"],
    )
    mine = Frame::Row.new(mark: Dev::Plan::State::Ready, driver: "bob", ref: "demo#2", caption: "Mine", depth: 0, focused: false)
    frame = Frame.new(screen: Frame::Screen::Board, title: "t", footer: "f", keys: "k", width: 50, height: 6, rows: [theirs, mine])

    Expect
    renderer.lines(frame) == [
      "t",
      "\e[2m❯   🟢 ready       alice  demo#1  A title that ru…\e[22m",
      "\e[2m                                  ↳ a reason\e[22m",
      "    🟢 ready       bob    demo#2  Mine",
      "f",
      "k",
    ]
    renderer.lines(frame).all? { |line| Dev::Plan::DisplayWidth.cells(line.delete_prefix("\e[2m").delete_suffix("\e[22m")) <= 50 }
  end

  test "a details frame wraps each fact under its label and each finding under its message; a log frame shows the text's last lines that fit, a line rewritten with carriage returns as it last stood" do
    Given
    details = Frame.new(
      screen: Frame::Screen::Details, title: "demo#10  Base", footer: "a notice", keys: "the keys", width: 40, height: 7,
      facts: [Frame::Fact.new(label: "state", text: "🛠️ built"), Frame::Fact.new(label: "", text: "a continuation of the fact above, long enough to wrap")],
      findings: ["✗ a failure whose message runs past the edge"],
    )
    log = Frame.new(screen: Frame::Screen::Log, title: "t", footer: "", keys: LOG_KEYS, width: 40, height: 5, text: "one\ntwo\nthree\rthree!\nfour\n")
    empty_log = Frame.new(screen: Frame::Screen::Log, title: "t", footer: "", keys: LOG_KEYS, width: 40, height: 5)

    Expect
    renderer.lines(details) == [
      "demo#10  Base",
      "state:     🛠️ built",
      "           a continuation of the fact",
      "           above, long enough to wrap",
      "  ✗ a failure whose message runs past",
      "a notice",
      "the keys",
    ]
    renderer.lines(log) == ["t", "three!", "four", "", LOG_KEYS]
    renderer.lines(empty_log) == ["t", "(no output yet)", "", "", LOG_KEYS]
  end

  test "a node the driver just dispatched renders ⏳ off the driver's own first pass, before any pass finishes (dev#1162)" do
    Given "a driver over a plan of one node, its first pass's stream as the record holds it"
    store = FakePlanStore.new.add("plans#1", title: "Plan", assignees: ["operator"]).add("demo#10", title: "Base", parent: "plans#1")
    executor = FakePlanExecutor.new
    events = []
    driver = Dev::Plan::Orchestrator.new(
      graph_reader: Dev::Plan::GraphReader.new(store: store), executor: executor, issues: FakePlanIssues.new, listener: ->(event) { events << event },
      driver: Dev::Plan::DriverIdentity.new(login: "operator"), runner: "local", watch_tick: 30,
    )
    driver.reconcile(ref("plans#1"))
    tree = Dev::Plan::StreamFacts.new

    When
    events.each { |event| tree.apply(JSON.parse(event.json)) }

    Then "the row is the node's last state, running with its run, the driver's login in the column; nothing the board inferred from the dispatch; " \
         "the pass's findings stand above it (plans#121)"
    model_of(tree).row(ref("demo#10")).state == Dev::Plan::State::Running
    board_lines = lines(tree, Dev::Plan::Board.new)
    board_lines.include?("❯   ⏳ running     operator  demo#10  Base — fake:#{executor.dispatches.fetch(0).id}")
    board_lines.any? { |line| line.include?("plans#1 is opaque") }
  end

  test "the board renders the rows in graph's columns — the driver beside the state, `—` for a node nobody drives, blank on a PR row — a sub-plan collapsed with `N of M`, the footer where the build is, every line within the width" do
    Given
    tree = stream_facts

    When
    drawn = lines(tree, Dev::Plan::Board.new)

    Then "a built node's PR is a row of its own under it, one level in, the PR's page on that row (dev#1180)"
    drawn == [
      "running · 20261223T100000Z-0001",
      "❯   🛠️ built       —  demo#10   Base",
      "      ✋ mergeable      demo#110  Base: the PR — https://github.com/d3mlabs/demo/pull/110",
      "  ▸ ⏳ running     —  plans#2   Sub-plan — 1 of 2",
      "    🛠️ built       —  demo#30   Prereq elsewhere (plans#3)",
      "      ✋ mergeable      demo#130  Prereq: the PR — https://github.com/d3mlabs/demo/pull/130",
      "",
      "",
      "driving",
      LEAF_KEYS,
    ]
    drawn.size == 10
    lines(tree, Dev::Plan::Board.new, width: 30).all? { |line| Dev::Plan::DisplayWidth.cells(line) <= 30 }
    lines(tree, Dev::Plan::Board.new, width: 30).fetch(1) == "❯   🛠️ built       —  demo#10…"
  end

  # plans#139, *the driver is a column, not a state* (dev#1383): the
  # stream's `driver` is the column, and a row whose driver is not the
  # record's identity is dimmed — the PR row under it with it; a model
  # without an identity dims nothing.
  test "the driver column reads each row's login off the stream, and a row another identity drives is dimmed under the record's identity" do
    Given
    stream = [
      state("demo#10", "built", plan: "plans#1", title: "Base", driver: "alice", pull_request: pull_request(110, title: "Base: the PR")),
      state("demo#11", "ready", plan: "plans#1", title: "Next", driver: "operator"),
      state("demo#12", "ready", plan: "plans#1", title: "Nobody's"),
    ]
    tree = stream_facts(parent: stream)
    identified = Dev::Plan::BoardModel.new(rows: tree.rows, identity: Dev::Plan::DriverIdentity.new(login: "operator"))

    When
    drawn = renderer.lines(composer.board(identified, tree, Dev::Plan::Board.new, status: Status::Running, paused: false, notice: nil, width: 120, height: 10))
    unidentified = lines(tree, Dev::Plan::Board.new)

    Then
    drawn[1..4] == [
      "\e[2m❯   🛠️ built       alice     demo#10   Base\e[22m",
      "\e[2m      ✋ mergeable             demo#110  Base: the PR — https://github.com/d3mlabs/demo/pull/110\e[22m",
      "    🟢 ready       operator  demo#11   Next",
      "\e[2m    🟢 ready       —         demo#12   Nobody's\e[22m",
    ]
    unidentified[1..4].none? { |line| line.include?("\e[") }
    unidentified[1..4].map { |line| line.delete_prefix("\e[2m").delete_suffix("\e[22m") } == drawn[1..4].map { |line| line.delete_prefix("\e[2m").delete_suffix("\e[22m") }
  end

  # dev#1180's table: ⏳ while checks run or GitHub has yet to compute
  # mergeability, 💥 conflicting (plans#128), ❌ a check failed, ✋
  # mergeable and green; a merged PR is the node's `done` and has no row.
  # The board prints the glyph and standing the stream carries.
  test "a built node's PR row reads #{glyph} #{standing} — #{label}" do
    Given
    stream = [
      state("demo#10", "built", plan: "plans#1", title: "Base",
        pull_request: pull_request(110, title: "Base: the PR", mergeable: mergeable, checks: checks, standing: standing, glyph: glyph)),
      state("demo#11", "ready", plan: "plans#1", title: "Next"),
    ]
    tree = stream_facts(parent: stream)

    Expect
    lines(tree, Dev::Plan::Board.new)[1..3] == [
      "❯   🛠️ built       —  demo#10   Base",
      "      #{glyph} #{standing.ljust(11)}    demo#110  Base: the PR — https://github.com/d3mlabs/demo/pull/110",
      "    🟢 ready       —  demo#11   Next",
    ]

    Where
    label                  | mergeable     | checks    | standing      | glyph
    "checks running"       | "mergeable"   | "pending" | "pending"     | "⏳"
    "mergeability unknown" | "unknown"     | "success" | "pending"     | "⏳"
    "conflicting"          | "conflicting" | "success" | "conflicting" | "💥"
    "conflicting and red"  | "conflicting" | "failure" | "conflicting" | "💥"
    "a check failed"       | "mergeable"   | "failure" | "red"         | "❌"
    "mergeable and green"  | "mergeable"   | "success" | "mergeable"   | "✋"
  end

  test "a built node whose PR carries `workflows-patch` reads 🧩 patch with the notice, as the stream's caption carries it (dev#1181)" do
    Given
    stream = [
      state("demo#10", "built", plan: "plans#1", title: "Base", pull_request: patched_pull_request(110, title: "Base: the PR")),
      state("demo#11", "ready", plan: "plans#1", title: "Next"),
    ]
    tree = stream_facts(parent: stream)

    Expect
    lines(tree, Dev::Plan::Board.new, width: 130)[1..3] == [
      "❯   🛠️ built       —  demo#10   Base",
      "      🧩 patch          demo#110  Base: the PR — workflow patch awaits an operator push — https://github.com/d3mlabs/demo/pull/110",
      "    🟢 ready       —  demo#11   Next",
    ]
  end

  test "a node done with its workflow patch unapplied says so on its row: the stream's reason is the derivation's caveat (dev#1181)" do
    Given
    stream = [
      state("demo#10", "done", plan: "plans#1", title: "Base", pr: "https://github.com/d3mlabs/demo/pull/110",
        reason: "merged with its workflow patch unapplied"),
    ]
    tree = stream_facts(parent: stream)

    Expect
    lines(tree, Dev::Plan::Board.new)[1..2] == [
      "❯   ✅ done        —  demo#10  Base — https://github.com/d3mlabs/demo/pull/110",
      "                               ↳ merged with its workflow patch unapplied",
    ]
  end

  # dev#1366: the row follows the PR, not the state — a rework pass under
  # way (`running`, the PR still 💥) and a failed one (`failed`, the PR
  # still ❌) keep the PR row the built node had.
  test "a #{node_state} node's open PR is a row under it, #{glyph} #{standing}, as a built node's is (dev#1366)" do
    Given
    stream = [
      state("demo#10", node_state, plan: "plans#1", title: "Base", run: run,
        pull_request: pull_request(110, title: "Base: the PR", mergeable: mergeable, checks: checks, standing: standing, glyph: glyph)),
      state("demo#11", "ready", plan: "plans#1", title: "Next"),
    ]
    tree = stream_facts(parent: stream)

    Expect
    lines(tree, Dev::Plan::Board.new)[1..3] == [
      "❯   #{node_line}",
      "      #{glyph} #{standing.ljust(11)}    demo#110  Base: the PR — https://github.com/d3mlabs/demo/pull/110",
      "    🟢 ready       —  demo#11   Next",
    ]

    Where
    node_state | run                           | mergeable     | checks    | standing      | glyph | node_line
    "running"  | "local:20261223T100000Z-0010" | "conflicting" | "success" | "conflicting" | "💥"   | "⏳ running     —  demo#10   Base — local:20261223T100000Z-0010"
    "failed"   | nil                           | "mergeable"   | "failure" | "red"         | "❌"   | "❌ failed      —  demo#10   Base"
  end

  test "a done node has no PR row: its merged PR is the node's line's link, as a stream without the object draws it" do
    Given
    stream = [
      state("demo#10", "done", plan: "plans#1", title: "Base", pr: "https://github.com/d3mlabs/demo/pull/110"),
      state("demo#11", "ready", plan: "plans#1", title: "Next"),
    ]
    tree = stream_facts(parent: stream)

    Expect
    lines(tree, Dev::Plan::Board.new)[1..3] == [
      "❯   ✅ done        —  demo#10  Base — https://github.com/d3mlabs/demo/pull/110",
      "    🟢 ready       —  demo#11  Next",
      "",
    ]
  end

  test "an expanded sub-plan's children are indented under it, a PR row one level under its node, before a sub-plan's children" do
    Given
    tree = stream_facts
    board = [Key::Down, Key::Down, Key::Right].reduce(Dev::Plan::Board.new) { |current, key| current.press(key, model_of(tree)) }

    Expect
    lines(tree, board)[1..6] == [
      "    🛠️ built       —  demo#10   Base",
      "      ✋ mergeable      demo#110  Base: the PR — https://github.com/d3mlabs/demo/pull/110",
      "❯ ▾ ⏳ running     —  plans#2   Sub-plan — 1 of 2",
      "      🛠️ built       —  demo#21   First of sub",
      "        ✋ mergeable      demo#121  First: the PR — https://github.com/d3mlabs/demo/pull/121",
      "      ⏳ running     —  demo#22   Second of sub — local:20261223T100100Z-0022",
    ]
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
    tree = stream_facts(parent: stream)

    When
    drawn = lines(tree, Dev::Plan::Board.new)
    narrow = lines(tree, Dev::Plan::Board.new, width: 60)

    Then
    drawn[1..3] == [
      "❯   🛠️ built       —  demo#10  Base — https://github.com/d3mlabs/demo/pull/10",
      "    ⛔ blocked     —  demo#11  #{title}",
      "                               ↳ blocked by demo#10 (built), plans#3 (held by its plan)",
    ]
    narrow[2..3] == [
      "    ⛔ blocked     —  demo#11  A title long enough to reach…",
      "                               ↳ blocked by demo#10 (built)…",
    ]
    narrow.all? { |line| Dev::Plan::DisplayWidth.cells(line) <= 60 }
  end

  test "scrolling to a focused row keeps its subline on the screen too" do
    Given "six leaves, the last one blocked, a screen with three rows for them"
    stream = (1..5).map { |n| state("demo##{n}", "ready", plan: "plans#1", title: "N#{n}") }
    stream << state("demo#6", "blocked", plan: "plans#1", title: "N6", reason: "blocked by demo#5 (ready)")
    tree = stream_facts(parent: stream)
    heights = ->(entry) { composer.row_height(tree, entry) }

    When
    at_bottom = (1..5).reduce(Dev::Plan::Board.new) { |board, _| board.press(Key::Down, model_of(tree)) }
      .scrolled_to_focus(model_of(tree), height: Frame.body_height(6), height_of: heights)

    Then "the two rows above it would have left no room for its subline"
    at_bottom.scroll == 4
    lines(tree, at_bottom, height: 6)[1..3] == [
      "    🟢 ready       —  demo#5  N5",
      "❯   ⛔ blocked     —  demo#6  N6",
      "                              ↳ blocked by demo#5 (ready)",
    ]
  end

  test "a board taller than the screen scrolls to keep the cursor shown: down past the bottom, up past the top" do
    Given "six leaves, a screen with three rows for them"
    stream = (1..6).map { |n| state("demo##{n}", "ready", plan: "plans#1", title: "N#{n}") }
    tree = stream_facts(parent: stream)
    rows_height = Frame.body_height(6)

    When
    at_bottom = (1..5).reduce(Dev::Plan::Board.new) { |board, _| board.press(Key::Down, model_of(tree)) }.scrolled_to_focus(model_of(tree), height: rows_height)
    back_to_top = (1..5).reduce(at_bottom) { |board, _| board.press(Key::Up, model_of(tree)) }.scrolled_to_focus(model_of(tree), height: rows_height)

    Then
    rows_height == 3
    at_bottom.scroll == 3
    lines(tree, at_bottom, height: 6)[1..3].map { |line| line[/demo#\d/] } == ["demo#4", "demo#5", "demo#6"]
    lines(tree, at_bottom, height: 6).fetch(3).start_with?("❯")
    back_to_top.scroll == 0
    lines(tree, back_to_top, height: 6).fetch(1).start_with?("❯")
  end

  test "the footer is the tally once written, `abandoned` for a driver that died without one; a sub-plan whose leaves the stream has not named yet counts by the store's count; a log's title names the leaf and the path" do
    Given
    tree = stream_facts
    tree.apply(tally(built: ["demo#10"], failed: ["demo#22"]))
    leaves_unsaid = stream_facts(parent: parent_stream.reject { |event| event["plan"] == "#{PLANS}#2" })
    abandoned = stream_facts
    log = ->(text, height) { renderer.lines(composer.log(ref("demo#10"), model_of(tree).row(ref("demo#10")), path: Pathname("/tmp/10.log"), text: text, width: 40, height: height)) }

    Expect
    lines(tree, Dev::Plan::Board.new, status: Status::Finished).fetch(-2) == "tally — built: demo#10 · failed: demo#22"
    lines(leaves_unsaid, Dev::Plan::Board.new).fetch(3).include?("Sub-plan — 0 of 2")
    lines(abandoned, Dev::Plan::Board.new, status: Status::Abandoned).fetch(-2) == "abandoned — the driver died without a tally"
    log.call("", 5) == ["demo#10  Base — /tmp/10.log", "(no output yet)", "", "", LOG_KEYS]
    log.call("one\ntwo\nthree\rthree!\nfour\n", 5) == ["demo#10  Base — /tmp/10.log", "three!", "four", "", LOG_KEYS]
  end

  test "the footer says a hold the driver announced until its next pass speaks, and names the error a tally ended on (dev#1222)" do
    Given "a driver holding for GitHub's reset; one whose hold a pass then ended; one whose tally carries an error"
    wait = { "schema" => "dev-plan-build/1", "event" => "wait", "plan" => "#{PLANS}#1", "until" => "2026-12-28T11:59:29Z", "reason" => "gh: API rate limit exceeded" }
    holding = stream_facts
    holding.apply(wait)
    resumed = stream_facts
    resumed.apply(wait)
    resumed.apply(parent_stream.find { |event| event["event"] == "state" })
    errored = stream_facts
    errored.apply(tally(built: ["demo#10"]).merge("error" => "gh api graphql failed: 502"))

    Expect
    lines(holding, Dev::Plan::Board.new).fetch(-2) == "waiting until 2026-12-28T11:59:29Z — gh: API rate limit exceeded"
    lines(resumed, Dev::Plan::Board.new).fetch(-2) == "driving"
    lines(errored, Dev::Plan::Board.new, status: Status::Finished).fetch(-2) == "tally — built: demo#10 — error: gh api graphql failed: 502"
  end

  # plans#136: the footer carries what the driver's last pass cost
  # against the hour, from its last `budget` event, after where the
  # driver is; a tally or an abandoned driver is the footer whole.
  test "the footer shows the budget from the last `budget` event — #{label} (plans#136)" do
    Given "the board's driver said two budgets; the second stands"
    resets_at = Time.utc(2026, 12, 29, 16, 34, 7)
    budget = lambda do |cost, remaining|
      { "schema" => "dev-plan-build/1", "event" => "budget", "plan" => "#{PLANS}#1", "cost" => cost, "remaining" => remaining, "resets_at" => "2026-12-29T16:34:07Z" }
    end
    tree = Dev::Plan::StreamFacts.new
    tree.apply(budget.call(131, 4251))
    tree.apply(budget.call(31, 4120))
    later.each { |event| tree.apply(event) }
    caption = "budget 4,120 left · this pass 31 · resets #{resets_at.getlocal.strftime("%H:%M")}"

    Expect "the footer whole on a screen wide enough for it; a narrower one cuts it as any line"
    tree.budget.fetch("cost") == 31
    lines(tree, Dev::Plan::Board.new, status: status, paused: paused, width: 140).fetch(-2) == footer.call(caption)

    Where
    label | later | status | paused | footer
    "driving" | [] | Status::Running | false | ->(caption) { "driving · #{caption}" }
    "paused" | [] | Status::Running | true | ->(caption) { "paused — nothing dispatched until b · #{caption}" }
    "holding for the reset" | [{ "schema" => "dev-plan-build/1", "event" => "wait", "plan" => "#{PLANS}#1", "until" => "2026-12-29T16:34:07Z", "reason" => "gh: API rate limit exceeded" }] | Status::Running | false | ->(caption) { "waiting until 2026-12-29T16:34:07Z — gh: API rate limit exceeded · #{caption}" }
    "at a lull" | [{ "schema" => "dev-plan-build/1", "event" => "state", "ref" => "#{REPO}#10", "plan" => "#{PLANS}#1", "title" => "Base", "state" => "built", "glyph" => "🛠️", "reason" => nil, "pr" => nil, "pull_request" => nil, "run" => nil, "external" => false, "sub_plan" => false, "nodes" => 0 }] | Status::Running | false | ->(caption) { "driving — nothing ready: 1 PR to merge · #{caption}" }
    "the tally is the footer whole" | [{ "schema" => "dev-plan-build/1", "event" => "tally", "plan" => "#{PLANS}#1", "built" => ["#{REPO}#10"], "failed" => [], "busy" => [], "held" => [], "not_planned" => [], "manual" => [], "worktrees" => {}, "logs" => {} }] | Status::Finished | false | ->(_caption) { "tally — built: demo#10" }
    "abandoned is the footer whole" | [] | Status::Abandoned | false | ->(_caption) { "abandoned — the driver died without a tally" }
  end

  test "a board that never heard a `budget` shows the driver's state alone" do
    Given
    silent = stream_facts

    Expect
    silent.budget.nil?
    lines(silent, Dev::Plan::Board.new).fetch(-2) == "driving"
  end

  # plans#136: the footer carries the tick the driver is paced to, from
  # its last `paced` event, after the budget line, until its next pass
  # speaks — a pass that says no `paced` waits its own tick.
  test "the footer shows `paced` from the driver's last `paced` event until its next pass speaks; a kind the board does not know is left unread" do
    Given "a driver that said its budget and a pacing; one whose next pass then spoke; one that heard a kind it does not know"
    budget = { "schema" => "dev-plan-build/1", "event" => "budget", "plan" => "#{PLANS}#1", "cost" => 44, "remaining" => 180, "resets_at" => "2026-12-29T16:34:07Z" }
    paced = { "schema" => "dev-plan-build/1", "event" => "paced", "plan" => "#{PLANS}#1", "tick" => 240, "resets_at" => "2026-12-29T16:34:07Z" }
    unheard = { "schema" => "dev-plan-build/1", "event" => "event-9", "plan" => "#{PLANS}#1", "tick" => 240 }
    budget_caption = "budget 180 left · this pass 44 · resets #{Time.utc(2026, 12, 29, 16, 34, 7).getlocal.strftime("%H:%M")}"
    pacing = stream_facts
    pacing.apply(budget)
    pacing.apply(paced)
    spoken = stream_facts
    spoken.apply(budget)
    spoken.apply(paced)
    spoken.apply(parent_stream.find { |event| event["event"] == "state" })
    older = stream_facts
    older.apply(unheard)

    Expect
    pacing.paced.fetch("tick") == 240
    lines(pacing, Dev::Plan::Board.new, width: 140).fetch(-2) == "driving · #{budget_caption} · paced 4 m"
    spoken.paced.nil?
    lines(spoken, Dev::Plan::Board.new, width: 140).fetch(-2) == "driving · #{budget_caption}"
    older.paced.nil?
    lines(older, Dev::Plan::Board.new).fetch(-2) == "driving"
    lines(older, Dev::Plan::Board.new) == lines(stream_facts, Dev::Plan::Board.new)
  end

  test "the footer names the driver's execution state off its `pause` events: paused until the flag lifts, driving otherwise (dev#1225)" do
    Given "a driver that said it is paused; one that said so then lifted it; one that never said"
    pause = pause_event(true)
    drive = pause_event(false)
    paused = stream_facts
    paused.apply(pause)
    lifted = stream_facts
    lifted.apply(pause)
    lifted.apply(drive)
    silent = stream_facts

    Expect
    paused.paused?
    lines(paused, Dev::Plan::Board.new).fetch(-2) == "paused — nothing dispatched until b"
    !lifted.paused?
    lines(lifted, Dev::Plan::Board.new).fetch(-2) == "driving"
    !silent.paused?
    lines(silent, Dev::Plan::Board.new).fetch(-2) == "driving"
  end

  test "the footer counts the lull from the rows' last states — #{label} (dev#1232)" do
    Given "each row as its last `state` event said it: ref, state, plan — a `plans#` ref a sub-plan's row"
    tree = Dev::Plan::StreamFacts.new
    rows.each do |ref_text, row_state, plan|
      tree.apply(state(ref_text, row_state, plan: plan, sub_plan: ref_text.start_with?("plans#")))
    end

    Expect
    model_of(tree).lull? == lull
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

  test "findings are sublines under their rows, ✗ or i at the title column; the plan's and the graph's under the title; the title counts them (plans#133: rows, not a pane)" do
    Given
    stream = [
      state("demo#10", "blocked", plan: "plans#1", title: "Base", reason: "blocked by demo#9 (ready)"),
      state("demo#11", "ready", plan: "plans#1", title: "Next"),
    ]
    tree = stream_facts(parent: stream)
    tree.apply(check("failure", "depends on demo#99, which is not a node of the plan", ref_text: "demo#10"))
    tree.apply(check("notice", "its PR targets main", ref_text: "demo#11"))
    tree.apply(check("failure", "a cycle: demo#10 → demo#11 → demo#10"))
    tree.apply(check("notice", "no milestone", ref_text: "plans#1"))

    When
    drawn = lines(tree, Dev::Plan::Board.new, height: 11)
    narrow = lines(tree, Dev::Plan::Board.new, height: 11, width: 50)

    Then "the reason's subline first, the findings' after it; the unplaced ones take rows off the page"
    drawn == [
      "running · 20261223T100000Z-0001 · 4 findings (2 failures)",
      "  ✗ a cycle: demo#10 → demo#11 → demo#10",
      "  i plans#1 no milestone",
      "❯   ⛔ blocked     —  demo#10  Base",
      "                               ↳ blocked by demo#9 (ready)",
      "                               ✗ depends on demo#99, which is not a node of the plan",
      "    🟢 ready       —  demo#11  Next",
      "                               i its PR targets main",
      "",
      "driving",
      LEAF_KEYS,
    ]
    narrow.fetch(5) == "                               ✗ depends on demo#…"
    narrow.all? { |line| Dev::Plan::DisplayWidth.cells(line) <= 50 }
    composer.row_height(tree, Dev::Plan::Board.new.entries(model_of(tree)).fetch(0)) == 3
    Frame.page_height(11, notes: tree.unplaced_findings(model_of(tree)).size) == 6
  end

  test "one finding reads singular: `1 finding (1 failure)`; none leaves the title alone" do
    Given
    tree = stream_facts
    tree.apply(check("failure", "orphan dependency", ref_text: "demo#10"))

    Expect
    lines(tree, Dev::Plan::Board.new).fetch(0) == "running · 20261223T100000Z-0001 · 1 finding (1 failure)"
    lines(stream_facts, Dev::Plan::Board.new).fetch(0) == "running · 20261223T100000Z-0001"
  end

  # The keys line follows the focused row and the driver (dev#1226).
  test "the keys line: #{label}" do
    Given "one row in the named state — a sub-plan's, a built node's with its PR row focused — or none"
    stream = case row
    when nil then []
    when "sub-plan" then [state("plans#2", "running", plan: "plans#1", sub_plan: true, nodes: 2)]
    when "pr" then [state("demo#10", "built", plan: "plans#1", pull_request: pull_request(110, title: "PR"))]
    when "red", "red pr" then [state("demo#10", "built", plan: "plans#1", pull_request: pull_request(110, title: "PR", checks: "failure", standing: "red", glyph: "❌"))]
    when "conflicting" then [state("demo#10", "built", plan: "plans#1", pull_request: pull_request(110, title: "PR", mergeable: "conflicting", standing: "conflicting", glyph: "💥"))]
    else [state("demo#10", row, plan: "plans#1")]
    end
    tree = stream_facts(parent: stream)
    focused = row&.end_with?("pr") ? Dev::Plan::Board.new.press(Key::Down, model_of(tree)) : Dev::Plan::Board.new

    Expect
    lines(tree, focused, status: status, paused: paused).fetch(-1) == keys

    Where
    label                                   | row        | status            | paused | keys
    "h on a node not held, p while driving" | "ready"    | Status::Running   | false  | LEAF_KEYS
    "r on a held row"                       | "held"     | Status::Running   | false  | "↑↓ move · ⏎ details · ← → fold · r resume · a assign · u release · p pause · f refresh · o open link · q detach"
    "r on a failed row"                     | "failed"   | Status::Running   | false  | "↑↓ move · ⏎ details · ← → fold · r resume · a assign · u release · p pause · f refresh · o open link · q detach"
    "b while paused"                        | "ready"    | Status::Running   | true   | "↑↓ move · ⏎ details · ← → fold · h hold · a assign · u release · b build · f refresh · o open link · q detach"
    "neither p, b nor f once the driver ended" | "ready" | Status::Finished  | false  | "↑↓ move · ⏎ details · ← → fold · h hold · a assign · u release · o open link · q detach"
    "nor for an abandoned one"              | "ready"    | Status::Abandoned | false  | "↑↓ move · ⏎ details · ← → fold · h hold · a assign · u release · o open link · q detach"
    "Enter folds a sub-plan; h holds it"    | "sub-plan" | Status::Running   | false  | "↑↓ move · ⏎ fold · ← → fold · h hold · a assign · u release · p pause · f refresh · o open link · q detach"
    "a PR row: Enter opens, no mark"        | "pr"       | Status::Running   | false  | PULL_REQUEST_KEYS
    "x on a node whose PR is ❌ (dev#1335)"  | "red"      | Status::Running   | false  | "↑↓ move · ⏎ details · ← → fold · h hold · a assign · u release · x rework · p pause · f refresh · o open link · q detach"
    "x on a node whose PR is 💥"             | "conflicting" | Status::Running | false | "↑↓ move · ⏎ details · ← → fold · h hold · a assign · u release · x rework · p pause · f refresh · o open link · q detach"
    "x on the ❌ PR's row"                   | "red pr"   | Status::Running   | false  | "↑↓ move · ⏎ open · ← → fold · x rework · p pause · f refresh · o open link · q detach"
    "x once the driver ended (plans#128)"   | "red"      | Status::Finished  | false  | "↑↓ move · ⏎ details · ← → fold · h hold · a assign · u release · x rework · o open link · q detach"
    "no rows yet"                           | nil        | Status::Running   | false  | "↑↓ move · ⏎ details · ← → fold · p pause · f refresh · o open link · q detach"
  end

  test "a notice takes the footer in place of the driver's state; the pressed flag the footer shows is the caller's, not the stream's" do
    Given
    tree = stream_facts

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
    tree = stream_facts(parent: stream)
    tree.apply(check("failure", "depends on demo#99, which is not a node of the plan and will never be, the ref being in another org's repo", ref_text: "demo#10"))
    tree.apply(check("notice", "its PR targets main", ref_text: "demo#10"))
    run = Dev::Plan::BuildRecord::RunRecord.new(
      ref: ref("demo#10"), dispatch_id: "20261223T100000Z-0010", status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Success,
      exit_status: 0, pid: 4242, dispatched_at: Time.utc(2026, 12, 23, 10, 0, 0), ended_at: Time.utc(2026, 12, 23, 10, 5, 0),
      worktree: Pathname("/tmp/wt/10"), log: Pathname("/tmp/builds/0001/10.log"),
    )

    When
    drawn = details_lines(tree, model_of(tree).row(ref("demo#10")), run: run, width: 100, height: 18)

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
      "marks:     none",
      "findings:  2 findings (1 failure)",
      "  ✗ depends on demo#99, which is not a node of the plan and will never be, the ref being in another",
      "    org's repo",
      "  i its PR targets main",
      "",
      "",
      "",
      "l log · o open issue · O open PR · esc back · q detach",
    ]
  end

  test "the details of a 🧩 node say its workflow patch awaits an operator push (dev#1181)" do
    Given
    stream = [state("demo#10", "built", plan: "plans#1", title: "Base", pull_request: patched_pull_request(110, title: "Base: the PR"))]
    tree = stream_facts(parent: stream)

    Expect
    details_lines(tree, model_of(tree).row(ref("demo#10")), run: nil, width: 140, height: 8)[3..4] == [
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
    tree = stream_facts(parent: stream)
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
    worktree_line = ->(text, run) { details_lines(tree, model_of(tree).row(ref(text)), run: run, width: 100, height: 12).grep(/^worktree:/) }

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
    tree = stream_facts(parent: stream)

    When
    running = details_lines(tree, model_of(tree).row(ref("demo#10")), run: nil, notice: "a notice", width: 80, height: 9)
    done = details_lines(tree, model_of(tree).row(ref("demo#11")), run: nil, width: 80, height: 9)

    Then
    running == [
      "demo#10  Base",
      "state:     ⏳ running",
      "plan:      plans#1",
      "pr:        none",
      "run:       https://github.com/d3mlabs/demo/actions/runs/777",
      "marks:     none",
      "findings:  none",
      "a notice",
      "l log · o open issue · esc back · q detach",
    ]
    done[3..4] == ["pr:        https://github.com/d3mlabs/demo/pull/111", "run:       none"]
    done.fetch(-1) == "l log · o open issue · O open PR · esc back · q detach"
  end
end
