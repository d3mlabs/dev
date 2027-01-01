# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "set"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/board_stream_fixtures"
require "support/pulled_plan_files"

# The board's model and position (dev#1155; dev#1280): a BoardModel
# derived over pulled plan files through the store port, or built from
# a recorded stream's rows for a record from before the files; what a
# StreamFacts keeps of the stream — the `dev-plan-build/1` objects a
# driver writes; a scripted key sequence through Board; and the keys a
# terminal's bytes parse to; no terminal, no lines. The renderer test
# draws these; the presenter test presses the keys over a view.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BoardTest < Minitest::Test
  include BoardStreamFixtures
  include PulledPlanFiles
  # A Where cell is evaluated on the class: the fixture's plans are reachable there too.
  extend PulledPlanFiles

  Key = Dev::Plan::Key
  State = Dev::Plan::State

  test "BoardModel.derive: a row per member of the build and per plan a member belongs to, in the reach's order, each node's state derived over the files and the runs; the blocker's tree under `upstream` alone" do
    Given "the board's plan pulled under a checkout, demo#22's pass under way — the sub-plan's leaf, so the sub-plan runs through it (plans#139)"
    dir = Pathname(Dir.mktmpdir("dev-plan-board-"))
    pull_files(dir, board_plan)
    reach = Dev::Plan::GraphReader.new(store: Dev::Plan::LocalStore.new(directory: Dev::Plan::Workspace.plans_dir_of(dir))).reach(ref("plans#1"))
    runs = { ref("demo#22") => run_record("demo#22", id: DEMO_22_ID).run }

    When
    whole = Dev::Plan::BoardModel.derive(reach: reach, runs: runs, upstream: true)
    subtree = Dev::Plan::BoardModel.derive(reach: reach, runs: runs, upstream: false)

    Then "the root is the top of its tree, named as its own plan; demo#30 and its plan are rows of the `--reach` build alone, both outside the subtree, the plan a second top"
    whole.rows.map { |row| [row.ref.to_s, row.state, row.plan.to_s, row.external] } == [
      ["#{PLANS}#1", State::Running, "#{PLANS}#1", false],
      ["#{REPO}#10", State::Built, "#{PLANS}#1", false], ["#{PLANS}#2", State::Running, "#{PLANS}#1", false],
      ["#{REPO}#21", State::Built, "#{PLANS}#2", false], ["#{REPO}#22", State::Running, "#{PLANS}#2", false],
      ["#{REPO}#30", State::Built, "#{PLANS}#3", true], ["#{PLANS}#3", State::Built, "#{PLANS}#3", true],
    ]
    subtree.rows.map { |row| row.ref.to_s } == ["#{PLANS}#1", "#{REPO}#10", "#{PLANS}#2", "#{REPO}#21", "#{REPO}#22"]
    whole.roots.map { |row| row.ref.to_s } == ["#{PLANS}#1", "#{PLANS}#3"]
    subtree.roots.map { |row| row.ref.to_s } == ["#{PLANS}#1"]
    whole.rows.map(&:top?) == [true, false, false, false, false, false, true]
    whole.rows.map(&:plan?) == [true, false, true, false, false, false, true]
    whole.children(ref("plans#1")).map { |row| row.ref.to_s } == ["#{REPO}#10", "#{PLANS}#2"]
    whole.children(ref("plans#2")).map { |row| row.ref.to_s } == ["#{REPO}#21", "#{REPO}#22"]
    whole.children(ref("plans#3")).map { |row| row.ref.to_s } == ["#{REPO}#30"]
    whole.progress(ref("plans#2")) == [1, 2]
    whole.progress(ref("plans#1")) == [1, 2]
    whole.progress(ref("plans#3")) == [1, 1]
    whole.row(ref("plans#2")).run.nil?
    whole.row(ref("plans#2")).nodes == 2
    whole.row(ref("demo#10")).pull_request.ref == ref("demo#110")
    whole.row(ref("demo#10")).pr == "https://github.com/d3mlabs/demo/pull/110"
    whole.row(ref("demo#22")).pull_request.nil?
    whole.row(ref("demo#22")).run == "local:#{DEMO_22_ID}"
    whole.row(ref("demo#10")).page == "https://github.com/d3mlabs/demo/issues/10"
    whole.in_flight?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#139, *driving is claiming* (dev#1300), *the driver is a column,
  # not a state* (dev#1383): every row carries its driver, the leaf is
  # `ready` whoever drives it, and the identity the record names decides
  # what the board does with the row — another's, or nobody's, is
  # `anothers?` (dimmed, no break in the lull) — and the board's standing
  # to the plan, read off the same fact: the driver of the ref the build
  # stands on.
  test "BoardModel.derive under an identity — #{label}: the leaf is ready with its driver in the row, anothers? and the lull read the driver against the identity, the standing the root's" do
    Given "a plan of one ready leaf, assigned as given, pulled under a checkout"
    dir = Pathname(Dir.mktmpdir("dev-plan-board-"))
    pull_files(dir, leaf_plan(assignees: assignees))
    reach = Dev::Plan::GraphReader.new(store: Dev::Plan::LocalStore.new(directory: Dev::Plan::Workspace.plans_dir_of(dir))).reach(ref("plans#1"))

    When
    model = Dev::Plan::BoardModel.derive(reach: reach, runs: {}, upstream: false, identity: Dev::Plan::DriverIdentity.new(login: "operator"))
    leaf = model.row(ref("demo#10"))

    Then
    [leaf.state, leaf.reason] == [State::Ready, nil]
    leaf.driver == (driver && Dev::Plan::DriverIdentity.new(login: driver))
    model.anothers?(leaf) == anothers
    model.anothers?(model.row(ref("plans#1"))) == anothers
    model.standing == Dev::Plan::BoardModel::Standing.new(driver: driver && Dev::Plan::DriverIdentity.new(login: driver), observing: observing)
    model.standing.unowned? == driver.nil?
    model.lull? == lull

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                                  | assignees    | driver     | anothers | observing | lull
    "the identity drives the plan"         | ["operator"] | "operator" | false    | false     | false
    "another identity drives it: observed" | ["alice"]    | "alice"    | true     | true      | true
    "nobody drives it: unowned"            | []           | nil        | true     | false     | true
  end

  test "a readback re-derives the rows with their drivers: a hold on an observed leaf reads held, its lift reads ready and another's again; without an identity, or off the stream, no row is another's and there is no standing" do
    Given
    dir = Pathname(Dir.mktmpdir("dev-plan-board-"))
    pull_files(dir, leaf_plan(assignees: ["alice"]))
    reach = Dev::Plan::GraphReader.new(store: Dev::Plan::LocalStore.new(directory: Dev::Plan::Workspace.plans_dir_of(dir))).reach(ref("plans#1"))
    model = Dev::Plan::BoardModel.derive(reach: reach, runs: {}, upstream: false, identity: Dev::Plan::DriverIdentity.new(login: "operator"))
    unidentified = Dev::Plan::BoardModel.derive(reach: reach, runs: {}, upstream: false)
    streamed = Dev::Plan::BoardModel.new(rows: stream_facts.rows)

    When
    model.apply_labels(ref("demo#10"), ["held"])
    held = model.row(ref("demo#10"))
    model.apply_labels(ref("demo#10"), [])
    lifted = model.row(ref("demo#10"))

    Then
    [held.state, held.driver, model.anothers?(held)] == [State::Held, Dev::Plan::DriverIdentity.new(login: "alice"), true]
    [lifted.state, lifted.driver, model.anothers?(lifted)] == [State::Ready, Dev::Plan::DriverIdentity.new(login: "alice"), true]
    unidentified.row(ref("demo#10")).state == State::Ready
    unidentified.anothers?(unidentified.row(ref("demo#10"))) == false
    unidentified.standing.nil?
    streamed.standing.nil?
    streamed.rows.none? { |row| streamed.anothers?(row) }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a row read off the stream carries the driver its state event did, and an identity given with the stream's rows reads it: #{label}" do
    Given
    event = { "ref" => "#{REPO}#10", "plan" => "#{PLANS}#1", "title" => "Base", "state" => "ready", "nodes" => 0 }.merge(fields)
    row = Dev::Plan::BoardModel::Row.from_h(event)
    model = Dev::Plan::BoardModel.new(rows: [row], identity: Dev::Plan::DriverIdentity.new(login: "operator"))

    Expect
    row.driver == (driver && Dev::Plan::DriverIdentity.new(login: driver))
    model.anothers?(row) == anothers
    model.lull? == anothers

    Where
    label                           | fields                     | driver     | anothers
    "the identity's"                | { "driver" => "operator" } | "operator" | false
    "another's"                     | { "driver" => "alice" }    | "alice"    | true
    "nobody's"                      | { "driver" => nil }        | nil        | true
    "a stream from before `driver`" | {}                         | nil        | true
  end

  # dev#1366: the PR row follows the PR, not the node's state. A rework
  # pass under way reads `running` off its run record (dev#1338) and the
  # PR is still open and 💥 on GitHub — the one time its standing matters
  # most to the operator, and the time the state-gated row went missing.
  test "BoardModel.derive: a node running a rework pass on its 💥 PR keeps the PR row, and the stream's row of the same pass agrees" do
    Given "a leaf built on a conflicting PR, the driver's rework rule, and its rework pass in flight"
    dir = Pathname(Dir.mktmpdir("dev-plan-board-"))
    conflicting = demo_pull_request(110, title: "Base: the PR", mergeable: Dev::Plan::PullRequest::Mergeability::Conflicting)
    pull_files(dir, leaf_plan(pull_request: conflicting))
    reach = Dev::Plan::GraphReader.new(store: Dev::Plan::LocalStore.new(directory: Dev::Plan::Workspace.plans_dir_of(dir))).reach(ref("plans#1"))
    runs = { ref("demo#10") => run_record("demo#10", id: "20261223T100000Z-0010").run }
    rule = Dev::Plan::ReworkRule.new(cap: 3, identity: DRIVER_LOGIN)

    When
    model = Dev::Plan::BoardModel.derive(reach: reach, runs: runs, upstream: false, rework: rule)
    row = model.row(ref("demo#10"))
    event = Dev::Plan::BuildEvent::NodeState.new(
      node: reach.node(ref("demo#10")), derived: Dev::Plan::Derivation.new(reach: reach, runs: runs, rework: rule).call.fetch(ref("demo#10")),
      run: runs.fetch(ref("demo#10")), external: false,
    )
    streamed = Dev::Plan::BoardModel::Row.from_h(JSON.parse(event.json))

    Then "the node reads running with its run, the PR row under it 💥; the stream's row carries the same PR"
    row.state == State::Running
    row.run == "local:20261223T100000Z-0010"
    row.pull_request.ref == ref("demo#110")
    row.pull_request.standing == Dev::Plan::PullRequest::Standing::Conflicting
    [streamed.state, streamed.pull_request] == [row.state, row.pull_request]
    Dev::Plan::Board.new.entries(model).map { |entry| [entry.ref.to_s, entry.depth, entry.pull_request?] } ==
      [["#{PLANS}#1", 0, false], ["#{REPO}#10", 1, false], ["#{REPO}#110", 2, true]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "Row.of: the PR row is the node's open PR in every state — #{label}" do
    Given
    node = leaf_plan(pull_request: pull_request).fetch_leaf(ref("demo#10"))

    When
    row = Dev::Plan::BoardModel::Row.of(
      node: node, plan: ref("plans#1"), derived: Dev::Plan::Derivation::Derived.new(state: state), run: nil, external: false, driver: nil,
    )

    Then
    [row.pull_request, row.pr] == [open ? pull_request : nil, pull_request&.url]

    Where
    label                         | state           | pull_request                                                                                                                      | open
    "failed, its PR ❌"            | State::Failed   | demo_pull_request(110, title: "Base: the PR", checks: Dev::Plan::PullRequest::Checks::Failure)                                    | true
    "unmarked, its PR ⏳"          | State::Unmarked | demo_pull_request(110, title: "Base: the PR", checks: Dev::Plan::PullRequest::Checks::Pending)                                    | true
    "done, its PR merged"         | State::Done     | PlanPullRequests.pull_request(url: "https://github.com/#{DEMO}/pull/110", head: "ai/110-x", title: "Base: the PR", merged: true) | false
    "running a first pass, no PR" | State::Running  | nil                                                                                                                              | false
  end

  # The root is counted through its rows, never beside them (dev#1282).
  test "a board with the plans' rows counts as the same rows without them — #{label}: the lull, its count, a pass in flight and a plan's progress" do
    Given "the plan pulled under a checkout in the posture given"
    dir = Pathname(Dir.mktmpdir("dev-plan-board-"))
    pull_files(dir, plan)
    reach = Dev::Plan::GraphReader.new(store: Dev::Plan::LocalStore.new(directory: Dev::Plan::Workspace.plans_dir_of(dir))).reach(ref("plans#1"))

    When
    with = Dev::Plan::BoardModel.derive(reach: reach, runs: {}, upstream: true)
    without = Dev::Plan::BoardModel.new(rows: with.rows.reject(&:top?))

    Then "the tops are rows, and no count moves for them"
    with.roots.map { |row| row.ref.to_s } == ["#{PLANS}#1", "#{PLANS}#3"]
    with.row(ref("plans#1")).state == root_state
    [with.lull?, with.lull, with.in_flight?, with.progress(ref("plans#2"))] == [without.lull?, without.lull, without.in_flight?, without.progress(ref("plans#2"))]
    with.lull == lull

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                                                       | plan                                                                               | root_state   | lull
    "a node ready"                                              | board_plan                                                                         | State::Ready | { State::Built => 3 }
    "the root held: the sub-plan held through it"               | board_plan.add("plans#1", title: "The plan", labels: ["held"])                     | State::Held  | { State::Built => 3 }
    "every node stuck: the root reads ready, the lull does not" | board_plan.add("demo#22", title: "Second of sub", parent: "plans#2", labels: ["held"]) | State::Ready | { State::Built => 3, State::Held => 1 }
  end

  test "a StreamFacts keeps each node's last state event as a row for a board without files — rows at every depth from the one stream (plans#139) — and the driver's tally" do
    Given
    facts = stream_facts

    When
    before = facts.tally
    facts.apply(tally(built: ["demo#10"]))
    tree = Dev::Plan::BoardModel.new(rows: facts.rows)

    Then "rows in first-seen order, demo#10's row its last event; roots are the rows whose plan is no row"
    tree.rows.map { |row| [row.ref.to_s, row.state.serialize] } ==
      [["#{REPO}#10", "built"], ["#{PLANS}#2", "running"], ["#{REPO}#21", "built"], ["#{REPO}#22", "running"], ["#{REPO}#30", "built"]]
    tree.roots.map { |row| row.ref.to_s } == ["#{REPO}#10", "#{PLANS}#2", "#{REPO}#30"]
    tree.children(ref("plans#2")).map { |row| row.ref.to_s } == ["#{REPO}#21", "#{REPO}#22"]
    tree.progress(ref("plans#2")) == [1, 2]
    tree.row(ref("demo#10")).pull_request.ref == ref("demo#110")
    tree.row(ref("demo#10")).pr == "https://github.com/d3mlabs/demo/pull/110"
    tree.row(ref("demo#22")).pull_request.nil?
    before.nil?
    facts.tally.fetch("built") == ["#{REPO}#10"]
  end

  test "a BoardModel reads a pass in flight off any row's state — #{label}: #{in_flight} (dev#1227)" do
    Given "the stream's state events, one per [ref, state] in order"
    facts = Dev::Plan::StreamFacts.new
    events.each { |ref_text, row_state| facts.apply(state(ref_text, row_state, plan: "plans#1")) }

    Expect
    Dev::Plan::BoardModel.new(rows: facts.rows).in_flight? == in_flight

    Where
    label                               | events                                                                                   | in_flight
    "nothing yet"                       | []                                                                                       | false
    "ready, built, failed, held"        | [["demo#10", "ready"], ["demo#11", "built"], ["demo#12", "failed"], ["demo#13", "held"]] | false
    "a queued pass"                     | [["demo#10", "ready"], ["demo#11", "queued"]]                                            | true
    "a running pass"                    | [["demo#10", "running"]]                                                                 | true
    "a pass that ran, then concluded"   | [["demo#10", "running"], ["demo#10", "built"]]                                           | false
    "a sub-plan running off its leaf"   | [["plans#2", "running"]]                                                                 | true
  end

  test "a done node has no PR row: a built one has its PR's row under it" do
    Given
    stream = [
      state("demo#10", "done", plan: "plans#1", title: "Base", pr: "https://github.com/d3mlabs/demo/pull/110"),
      state("demo#11", "built", plan: "plans#1", title: "Next", pull_request: pull_request(111, title: "Next: the PR")),
    ]
    tree, = stream_model(parent: stream)

    Expect
    Dev::Plan::Board.new.entries(tree).map { |entry| [entry.ref.to_s, entry.depth, entry.pull_request?] } ==
      [["#{REPO}#10", 0, false], ["#{REPO}#11", 0, false], ["#{REPO}#111", 1, true]]
  end

  test "a built sub-plan counts as progress only when every node's PR is a base: a red PR among them holds the count" do
    Given
    stream = [
      state("plans#2", "built", plan: "plans#1", title: "Sub-plan", sub_plan: true, nodes: 2),
      state("demo#21", "built", plan: "plans#2", title: "Green", pull_request: pull_request(121, title: "Green PR")),
      state("demo#22", "built", plan: "plans#2", title: "Red", pull_request: pull_request(122, title: "Red PR", checks: "failure", standing: "red", glyph: "❌")),
    ]
    tree, = stream_model(parent: stream)

    Expect
    tree.progress(ref("plans#2")) == [1, 2]
    # The built sub-plan is judged through its children: the red PR holds it back from its own plan's count.
    tree.progress(ref("plans#1")) == [0, 1]
  end

  test "a built sub-plan whose every PR is a base counts as progress for its plan" do
    Given
    stream = [
      state("plans#2", "built", plan: "plans#1", title: "Sub-plan", sub_plan: true, nodes: 1),
      state("demo#21", "built", plan: "plans#2", title: "Green", pull_request: pull_request(121, title: "Green PR")),
    ]
    tree, = stream_model(parent: stream)

    Expect
    tree.progress(ref("plans#1")) == [1, 1]
  end

  test "keys: ↓ moves, → expands the sub-plan under the cursor (its nodes indented, in stream order), ← collapses, Space and Enter toggle, ← on a child goes to its plan; state keyed by ref" do
    Given
    tree, = stream_model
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
    board.folds == { ref("plans#2") => true }
    board.focus == ref("plans#2")
    down_into.focus == ref("demo#21")
    back_up.focus == ref("plans#2")
    back_up.folds == { ref("plans#2") => true }
    collapsed.folds == { ref("plans#2") => false }
    collapsed.entries(tree).size == 5
    toggled.folds == { ref("plans#2") => false }
    board.press(Key::Up, tree).focus == ref("demo#110")
    board.press(Key::Up, tree).press(Key::Up, tree).focus == ref("demo#10")
    board.press(Key::Up, tree).press(Key::Left, tree).focus == ref("demo#10")
    board.press(Key::Up, tree).press(Key::Right, tree).focus == ref("demo#110")
    board.press(Key::Up, tree).press(Key::Space, tree).folds == { ref("plans#2") => true }
    down_into.press(Key::Down, tree).focus == ref("demo#121")
    down_into.press(Key::Down, tree).press(Key::Down, tree).focus == ref("demo#22")
    (1..4).reduce(board) { |current, _| current.press(Key::Down, tree) }.focus == ref("demo#30")
    fresh.press(Key::Right, tree).equal?(fresh)
    fresh.press(Key::Open, tree).equal?(fresh)
  end

  # The plan's root is a row (plans#135; dev#1282).
  test "keys on a tree with its root: open until folded, ← on it folds it and on a top-level node lands on it, Space and Enter toggle it, ← on a folded root stays" do
    Given "the board's plan as the files show it, the sub-plan's leaf under way"
    dir = Pathname(Dir.mktmpdir("dev-plan-board-"))
    pull_files(dir, board_plan)
    reach = Dev::Plan::GraphReader.new(store: Dev::Plan::LocalStore.new(directory: Dev::Plan::Workspace.plans_dir_of(dir))).reach(ref("plans#1"))
    tree = Dev::Plan::BoardModel.derive(reach: reach, runs: { ref("demo#22") => run_record("demo#22", id: DEMO_22_ID).run }, upstream: true)
    fresh = Dev::Plan::Board.new

    When
    folded = fresh.press(Key::Left, tree)
    from_node = fresh.press(Key::Down, tree).press(Key::Left, tree)
    toggled = fresh.press(Key::Enter, tree).press(Key::Space, tree)
    other_top = (1..4).reduce(fresh) { |board, _| board.press(Key::Down, tree) }

    Then "two trees, each open at its top; the first fold shuts the root's alone"
    fresh.entries(tree).map { |entry| [entry.ref.to_s, entry.depth] } == [
      ["#{PLANS}#1", 0], ["#{REPO}#10", 1], ["#{REPO}#110", 2], ["#{PLANS}#2", 1], ["#{PLANS}#3", 0], ["#{REPO}#30", 1], ["#{REPO}#130", 2],
    ]
    fresh.current(tree).ref == ref("plans#1")
    fresh.open?(tree.row(ref("plans#1")))
    !fresh.open?(tree.row(ref("plans#2")))
    folded.entries(tree).map { |entry| entry.ref.to_s } == ["#{PLANS}#1", "#{PLANS}#3", "#{REPO}#30", "#{REPO}#130"]
    folded.folds == { ref("plans#1") => false }
    folded.press(Key::Left, tree).equal?(folded)
    folded.press(Key::Right, tree).entries(tree).size == 7
    from_node.focus == ref("plans#1")
    toggled.folds == { ref("plans#1") => true }
    other_top.focus == ref("plans#3")
    other_top.press(Key::Left, tree).folds == { ref("plans#3") => false }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a board taller than the page scrolls to keep the cursor on it — by each row's height, a subline counted: down past the bottom, up past the top" do
    Given "six leaves, the last one blocked, a page of three lines"
    stream = (1..5).map { |n| state("demo##{n}", "ready", plan: "plans#1", title: "N#{n}") }
    stream << state("demo#6", "blocked", plan: "plans#1", title: "N6", reason: "blocked by demo#5 (ready)")
    tree, = stream_model(parent: stream)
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

  test "Key.scan: #{bytes.inspect} is #{keys.inspect}" do
    Expect
    Dev::Plan::Key.scan(bytes) == keys

    Where
    bytes   | keys
    "\e[A"  | [Key::Up]
    "\eOA"  | [Key::Up]
    "\e[B"  | [Key::Down]
    "\e[C"  | [Key::Right]
    "\eOD"  | [Key::Left]
    "\r"    | [Key::Enter]
    "\n"    | [Key::Enter]
    " "     | [Key::Space]
    "\e"    | [Key::Escape]
    "q"     | [Key::Quit]
    "o"     | [Key::Open]
    "O"     | [Key::OpenPullRequest]
    "h"     | [Key::Hold]
    "r"     | [Key::Resume]
    "p"     | [Key::Pause]
    "b"     | [Key::Build]
    "l"     | [Key::Log]
    "f"     | [Key::Refresh]
    "x"     | [Key::Rework]
    "a"     | [Key::Assign]
    "u"     | [Key::Release]
    "z"     | []
    "\e[Z"  | []
    ""      | []
  end

  # What one read delivers when keys arrive faster than a tick: a wheel
  # notch's three arrows, a held arrow's repeats, a letter after an
  # arrow, Escape before one. Every key is kept, in order; the bytes of
  # a key the board has no use for are skipped and the keys around them
  # kept.
  test "Key.scan cuts a read of several keys into each of them, in order: #{bytes.inspect} is #{keys.inspect}" do
    Expect
    Dev::Plan::Key.scan(bytes) == keys

    Where
    bytes              | keys
    "\e[A\e[A\e[A"     | [Key::Up, Key::Up, Key::Up]
    "\e[B\eOB\e[B"     | [Key::Down, Key::Down, Key::Down]
    "\e[Bq"            | [Key::Down, Key::Quit]
    "\e\e[A"           | [Key::Escape, Key::Up]
    "\e[A\e"           | [Key::Up, Key::Escape]
    "h\e[Zr"           | [Key::Hold, Key::Resume]
    "\e[A" * 20        | [Key::Up] * 20
  end

  # The findings, as the board keeps the stream's `check` events (dev#1226).
  test "a StreamFacts keeps the stream's check findings: a node's under its ref, the plan's and the graph's unplaced; a scope's next batch replaces its last whole" do
    Given "a first batch under the plan; then a second, one finding fewer, as a re-deriving driver would write it"
    tree, facts = stream_model
    first = [
      check("failure", "depends on #demo#99, which is not a node of the plan", ref_text: "demo#10"),
      check("notice", "the PR is open", ref_text: "demo#10"),
      check("failure", "a cycle: demo#10 → demo#11 → demo#10"),
      check("notice", "plan has no milestone", ref_text: "plans#1"),
    ]
    second = [check("notice", "the PR is open", ref_text: "demo#10")]

    When
    first.each { |event| facts.apply(event) }
    after_first = [facts.findings.size, facts.failures, facts.findings_of(ref("demo#10")).map(&:message), facts.unplaced_findings(tree).map(&:message)]
    facts.apply(parent_stream.fetch(0))
    second.each { |event| facts.apply(event) }

    Then
    after_first == [
      4, 2, ["depends on #demo#99, which is not a node of the plan", "the PR is open"],
      ["a cycle: demo#10 → demo#11 → demo#10", "plan has no milestone"],
    ]
    facts.findings.map(&:message) == ["the PR is open"]
    facts.failures == 0
    facts.findings_of(ref("demo#10")).fetch(0).glyph == "i"
    facts.unplaced_findings(tree) == []
  end

  test "one run of the checks holds findings at every depth: a finding about a sub-plan's node stands beside the root's in the same batch (plans#139)" do
    Given
    facts = stream_facts
    facts.apply(check("failure", "orphan dependency", ref_text: "demo#10"))

    When
    facts.apply(check("notice", "a note of the sub-plan's", ref_text: "demo#21", plan: "plans#2"))

    Then
    facts.findings.map(&:message) == ["orphan dependency", "a note of the sub-plan's"]
    facts.failures == 1
  end

  test "PulledFiles.moved?: the first look finds the files, a look after a write finds them moved, a look after nothing does not; a directory without files never moves" do
    Given
    dir = Pathname(Dir.mktmpdir("dev-plan-board-"))
    plans_dir = Dev::Plan::Workspace.plans_dir_of(dir)
    watched = Dev::Plan::PulledFiles.new(directory: plans_dir)
    empty = Dev::Plan::PulledFiles.new(directory: plans_dir)

    When
    before_any = [empty.moved?, empty.moved?]
    written = pull_files(dir, leaf_plan)
    first = watched.moved?
    still = watched.moved?
    written.fetch(0).write("#{written.fetch(0).read}\nan edit\n")
    after_write = watched.moved?
    written.fetch(1).delete
    after_removal = watched.moved?
    quiet = watched.moved?

    Then
    before_any == [false, false]
    [first, still, after_write, after_removal, quiet] == [true, false, true, true, false]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "PulledFiles.moved?: a plan file the listing finds but the stat cannot — gone between the two — is left for the next look, not a crash" do
    Given "pulled files, looked at once"
    dir = Pathname(Dir.mktmpdir("dev-plan-board-"))
    plans_dir = Dev::Plan::Workspace.plans_dir_of(dir)
    pull_files(dir, leaf_plan)
    watched = Dev::Plan::PulledFiles.new(directory: plans_dir)
    first = watched.moved?

    When "a plan file that is a link to nothing appears — listed, yet no stat answers for it — and goes"
    File.symlink(plans_dir / "gone.plan.md", plans_dir / "vanishing.plan.md")
    with_link = watched.moved?
    (plans_dir / "vanishing.plan.md").delete
    without = watched.moved?

    Then "the first look found the files; what cannot be stat-ed is no mark, so nothing moved"
    [first, with_link, without] == [true, false, false]

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
