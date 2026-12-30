# typed: false
# frozen_string_literal: true

require "set"
require "test_helper"
require "dev/plan"
require "support/board_stream_fixtures"

# The board's model and position (dev#1155): a recorded stream — the
# `dev-plan-build/1` objects a driver writes — into a BoardState, a
# scripted key sequence through Board, and the keys a terminal's bytes
# parse to; no terminal, no lines. The renderer test draws these; the
# presenter test presses the keys over a view.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BoardTest < Minitest::Test
  include BoardStreamFixtures

  Key = Dev::Plan::Key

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
    tree.sub_plan_dispatches == { ref("plans#2") => CHILD_ID }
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

  test "a done node has no PR row: a built one has its PR's row under it" do
    Given
    stream = [
      state("demo#10", "done", plan: "plans#1", title: "Base", pr: "https://github.com/d3mlabs/demo/pull/110"),
      state("demo#11", "built", plan: "plans#1", title: "Next", pull_request: pull_request(111, title: "Next: the PR")),
    ]
    tree = board_state(parent: stream, child: [])

    Expect
    Dev::Plan::Board.new.entries(tree).map { |entry| [entry.ref.to_s, entry.depth, entry.pull_request?] } ==
      [["#{REPO}#10", 0, false], ["#{REPO}#11", 0, false], ["#{REPO}#111", 1, true]]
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
    down_into = board.press(Key::Down, tree)
    back_up = down_into.press(Key::Left, tree)
    collapsed = back_up.press(Key::Left, tree)
    toggled = collapsed.press(Key::Space, tree).press(Key::Enter, tree)

    Then "a PR row sits one level under its node, before a sub-plan's children; ← on it goes to its node, → and Space leave it"
    board.entries(tree).map { |entry| [entry.ref.to_s, entry.depth] } == [
      ["#{REPO}#10", 0], ["#{REPO}#110", 1], ["#{PLANS}#2", 0], ["#{REPO}#21", 1], ["#{REPO}#121", 2], ["#{REPO}#22", 1], ["#{REPO}#30", 0], ["#{REPO}#130", 1],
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

  test "a board taller than the page scrolls to keep the cursor on it — by each row's height, a subline counted: down past the bottom, up past the top" do
    Given "six leaves, the last one blocked, a page of three lines"
    stream = (1..5).map { |n| state("demo##{n}", "ready", plan: "plans#1", title: "N#{n}") }
    stream << state("demo#6", "blocked", plan: "plans#1", title: "N6", reason: "blocked by demo#5 (ready)")
    tree = board_state(parent: stream, child: [])
    two_for_the_last = ->(entry) { entry.ref == ref("demo#6") ? 2 : 1 }

    When
    at_bottom = (1..5).reduce(Dev::Plan::Board.new) { |board, _| board.press(Key::Down, tree) }
    one_row_each = at_bottom.scrolled_to_focus(tree, height: 3)
    with_subline = at_bottom.scrolled_to_focus(tree, height: 3, height_of: two_for_the_last)
    back_to_top = (1..5).reduce(one_row_each) { |board, _| board.press(Key::Up, tree) }.scrolled_to_focus(tree, height: 3)

    Then "the two rows above a two-line row would leave no room for its second line"
    one_row_each.scroll == 3
    with_subline.scroll == 4
    back_to_top.scroll == 0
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
end
