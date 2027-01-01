# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/board_stream_fixtures"
require "support/fake_board_view"
require "support/fake_label_store"
require "support/fake_plan_executor"
require "support/fake_plan_store"
require "support/pulled_plan_files"

# The board's presenter (plans#135, *MVP with a passive view*; dev#1280,
# *the model is the plan's pulled files behind the store port*): every
# key's rule over a model derived from the pulled plan files a driver
# leaves under its checkout and the runs its records hold, the streams
# handed to it event by event as the host would for the driver's status,
# its sub-plans' dispatches, its findings and its tally, and a
# FakeBoardView that keeps the frames shown — no terminal, no lines. What
# is asserted is the frame's fields: which screen, which row the cursor
# is on, the footer, the pages opened.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BoardPresenterTest < Minitest::Test
  include BoardStreamFixtures
  include PulledPlanFiles
  # A Where cell is evaluated on the class: the fixture's PRs are reachable there too.
  extend PulledPlanFiles

  Key = Dev::Plan::Key
  Screen = Dev::Plan::Frame::Screen
  Outcome = Dev::Plan::BoardPresenter::Outcome
  State = Dev::Plan::State
  # The title names the driver's status and dispatch id: the ref is its own row's (dev#1282).
  BOARD_TITLE = "running · 20261223T100000Z-0001"
  LEAF_KEYS = "↑↓ move · ⏎ details · ← → fold · h hold · a assign · u release · p pause · f refresh · o open link · q detach"
  PLAN_KEYS = "↑↓ move · ⏎ fold · ← → fold · h hold · a assign · u release · p pause · f refresh · o open link · q detach"
  HELD_LEAF_KEYS = "↑↓ move · ⏎ details · ← → fold · r resume · a assign · u release · p pause · f refresh · o open link · q detach"
  PAUSED_LEAF_KEYS = "↑↓ move · ⏎ details · ← → fold · h hold · a assign · u release · b build · f refresh · o open link · q detach"
  PAUSED_PLAN_KEYS = "↑↓ move · ⏎ fold · ← → fold · h hold · a assign · u release · b build · f refresh · o open link · q detach"
  HELD_PLAN_KEYS = "↑↓ move · ⏎ fold · ← → fold · r resume · a assign · u release · p pause · f refresh · o open link · q detach"
  PULL_REQUEST_KEYS = "↑↓ move · ⏎ open · ← → fold · p pause · f refresh · o open link · q detach"
  # The keys on a built node whose PR is 💥 or ❌, and on that PR row: `x` asks its rework (dev#1335).
  REWORK_LEAF_KEYS = "↑↓ move · ⏎ details · ← → fold · h hold · a assign · u release · x rework · p pause · f refresh · o open link · q detach"
  REWORK_PULL_REQUEST_KEYS = "↑↓ move · ⏎ open · ← → fold · x rework · p pause · f refresh · o open link · q detach"
  REWORK_ASKED = "rework asked for demo#10 — the row follows at the driver's next pass"
  NOT_REWORKABLE = "demo#10 has a PR whose standing is mergeable, not conflicting or red — nothing to rework"
  DETAILS_KEYS = "l log · o open issue · O open PR · esc back · q detach"
  PAUSED = "paused — nothing dispatched until b"
  # The org's build user, whom `a` hands a row to (dev#1299).
  BUILD_USER = Dev::Plan::DriverIdentity::BUILD_USER_LOGIN
  # The rows of the board over `board_plan`, as the first frame lists them: each ref, its depth and its fold —
  # each plan the build follows open at the top of its tree, the sub-plan folded.
  BOARD_ROWS = [
    ["plans#1", 0, "expanded"], ["demo#10", 1, "leaf"], ["demo#110", 2, "leaf"], ["plans#2", 1, "collapsed"],
    ["plans#3", 0, "expanded"], ["demo#30", 1, "leaf"], ["demo#130", 2, "leaf"],
  ].freeze
  # The same rows with the sub-plan unfolded.
  UNFOLDED_ROWS = %w[plans#1 demo#10 demo#110 plans#2 demo#21 demo#121 demo#22 plans#3 demo#30 demo#130].freeze
  # The keys that put the cursor on demo#10, the first node under the root.
  TO_LEAF = [Key::Down].freeze
  # The keys that put the cursor on the sub-plan.
  TO_SUB_PLAN = [Key::Down, Key::Down, Key::Down].freeze

  # The store's writes an act makes, as the label store records them.
  HOLD_WRITE = [[:add, "d3mlabs/demo#10", ["held"]]].freeze
  LIFT_HELD = [[:remove, "d3mlabs/demo#10", "held"]].freeze
  CLEAR_FAILED = [[:remove, "d3mlabs/demo#10", "failed"]].freeze

  class << self
    # A row's reason as the board draws it under the row. Evaluated in
    # a Where cell, on the class.
    def subline(reason)
      "#{Dev::Plan::TerminalRow::SUBLINE_MARK}#{reason}"
    end
  end

  # A presenter over real record files and the pulled plan files of the
  # plan given — none for a record whose driver predates them — the
  # driver's one stream handed over as the host tails it (plans#139),
  # then what the host does on its first tick: the files found, the
  # model derived; the tick's frame. The keys act (dev#1278) over the
  # label store given — an empty one by default — and `x` reads the
  # node's PR through the store the files were pulled from, as on GitHub
  # the files and the act read one store (dev#1335).
  #
  # @param runs [Array<Dev::Plan::BuildRecord::RunRecord>] runs the record holds beyond the fixture's
  def presenter_over(dir, plan: board_plan, parent: parent_stream, pid: stand_in_driver, issues: FakeLabelStore.new,
    size: [12, 120], reach: true, runs: [], parent_runs: [demo_10_run])
    records, record = records_of(dir, parent: parent, pid: pid, reach: reach, parent_runs: parent_runs)
    runs.each { |run| record.write_run(run) }
    pull_files(dir, plan) if plan
    view = FakeBoardView.new(size: size)
    acts = Dev::Plan::BoardActs.new(issues: issues, store: plan || FakePlanStore.new)
    presenter = Dev::Plan::BoardPresenter.new(view: view, record: record, acts: acts, records: records)
    feed(presenter, record)
    presenter.on_snapshot if plan
    presenter.on_tick(ended: false)
    [presenter, view, record]
  end

  # @return [void] every event of the record's stream into the presenter, as the host hands them
  def feed(presenter, record)
    record.events_after(0).fetch(0).each { |event| presenter.on_event(event) }
  end

  # @return [String, nil] the ref of the row the cursor is on, in a board frame
  def focused(frame)
    frame.rows.find(&:focused)&.ref
  end

  # @return [Array] a board frame's rows as ref, mark and caption
  def listed(frame)
    frame.rows.map { |row| [row.ref, row.mark, row.caption] }
  end

  # @return [Array] a board frame's rows as drawn — ref, mark, caption, sublines, focus — for two frames to be compared by
  def drawn(frame)
    frame.rows.map { |row| [row.ref, row.mark, row.caption, row.sublines, row.focused] }
  end

  # @return [Array] a row's every field, for two rows to be compared by
  def row_facts(row)
    [row.ref, row.plan, row.title, row.state, row.reason, row.pr, row.pull_request, row.run, row.external, row.nodes, row.marks]
  end

  test "#{label}: #{key.inspect} on the #{setup.empty? ? "board" : "screen after #{setup.map(&:serialize).join(", ")}"}" do
    Given "the board over the pulled files and the two streams, the cursor on demo#10, the keys before pressed"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir)
    (TO_LEAF + setup).each { |earlier| presenter.on_key(earlier) }
    shown_before = view.frames.size

    When
    outcome = presenter.on_key(key)
    frame = view.last_frame

    Then "one frame shown for the key; the screen, the cursor, the footer and the pages opened as the key's rule says"
    view.frames.size == shown_before + 1
    [frame.screen, focused(frame), frame.footer, view.urls, outcome] == [screen, cursor, footer, urls, result]
    frame.title == (screen == Screen::Board ? BOARD_TITLE : "demo#10  Base") || frame.title.start_with?("demo#10  Base — ")

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                                        | setup                               | key                   | screen          | cursor     | footer    | urls                                          | result
    "↑ from the first node lands on the root"    | []                                  | Key::Up               | Screen::Board   | "plans#1"  | "driving" | []                                            | nil
    "↓ moves onto the PR row"                    | []                                  | Key::Down             | Screen::Board   | "demo#110" | "driving" | []                                            | nil
    "→ on a leaf is nothing"                     | []                                  | Key::Right            | Screen::Board   | "demo#10"  | "driving" | []                                            | nil
    "← on a top-level node lands on the root"    | []                                  | Key::Left             | Screen::Board   | "plans#1"  | "driving" | []                                            | nil
    "→ expands the sub-plan under the cursor"    | [Key::Down, Key::Down]              | Key::Right            | Screen::Board   | "plans#2"  | "driving" | []                                            | nil
    "← collapses it"                             | [Key::Down, Key::Down, Key::Right]  | Key::Left             | Screen::Board   | "plans#2"  | "driving" | []                                            | nil
    "← on a child goes to its plan"              | [Key::Down, Key::Down, Key::Right, Key::Down] | Key::Left   | Screen::Board   | "plans#2"  | "driving" | []                                            | nil
    "Space toggles the fold"                     | [Key::Down, Key::Down]              | Key::Space            | Screen::Board   | "plans#2"  | "driving" | []                                            | nil
    "⏎ on a leaf opens its details"              | []                                  | Key::Enter            | Screen::Details | nil        | ""        | []                                            | nil
    "⏎ on a PR row opens the PR, the board stays" | [Key::Down]                        | Key::Enter            | Screen::Board   | "demo#110" | "driving" | ["https://github.com/d3mlabs/demo/pull/110"]  | nil
    "⏎ on a sub-plan folds it"                   | [Key::Down, Key::Down]              | Key::Enter            | Screen::Board   | "plans#2"  | "driving" | []                                            | nil
    "o opens the node's issue"                   | []                                  | Key::Open             | Screen::Board   | "demo#10"  | "driving" | ["https://github.com/d3mlabs/demo/issues/10"] | nil
    "o on a PR row opens the PR"                 | [Key::Down]                         | Key::Open             | Screen::Board   | "demo#110" | "driving" | ["https://github.com/d3mlabs/demo/pull/110"]  | nil
    "O on the board is nothing"                  | []                                  | Key::OpenPullRequest  | Screen::Board   | "demo#10"  | "driving" | []                                            | nil
    "l on the board is nothing"                  | []                                  | Key::Log              | Screen::Board   | "demo#10"  | "driving" | []                                            | nil
    "esc on the board is nothing"                | []                                  | Key::Escape           | Screen::Board   | "demo#10"  | "driving" | []                                            | nil
    "h holds the node, the footer says so"       | []                                  | Key::Hold             | Screen::Board   | "demo#10"  | "held demo#10" | []                                       | nil
    "h on a PR row is nothing"                   | [Key::Down]                         | Key::Hold             | Screen::Board   | "demo#110" | "driving" | []                                            | nil
    "r on a node neither held nor failed"        | []                                  | Key::Resume           | Screen::Board   | "demo#10"  | "demo#10 is neither held nor failed, and carries no rework count" | [] | nil
    "p pauses the driver at once"                | []                                  | Key::Pause            | Screen::Board   | "demo#10"  | PAUSED    | []                                            | nil
    "b lifts the pause"                          | [Key::Pause]                        | Key::Build            | Screen::Board   | "demo#10"  | "driving" | []                                            | nil
    "f wakes the driver, nothing else"           | []                                  | Key::Refresh          | Screen::Board   | "demo#10"  | "driving" | []                                            | nil
    "f in the details is nothing"                | [Key::Enter]                        | Key::Refresh          | Screen::Details | nil        | ""        | []                                            | nil
    "x on a node whose PR is a base is refused"  | []                                  | Key::Rework           | Screen::Board   | "demo#10"  | NOT_REWORKABLE | []                                       | nil
    "x in the details is nothing"                | [Key::Enter]                        | Key::Rework           | Screen::Details | nil        | ""        | []                                            | nil
    "a on a PR row is nothing"                   | [Key::Down]                         | Key::Assign           | Screen::Board   | "demo#110" | "driving" | []                                            | nil
    "a hands the node to the build user"         | []                                  | Key::Assign           | Screen::Board   | "demo#10"  | "handed demo#10 to `#{BUILD_USER}`" | []                  | nil
    "a in the details is nothing"                | [Key::Enter]                        | Key::Assign           | Screen::Details | nil        | ""        | []                                            | nil
    "u on a PR row is nothing"                   | [Key::Down]                         | Key::Release          | Screen::Board   | "demo#110" | "driving" | []                                            | nil
    "u on a node inheriting its driver"          | []                                  | Key::Release          | Screen::Board   | "demo#10"  | "demo#10 has no driver of its own to release" | []        | nil
    "u in the details is nothing"                | [Key::Enter]                        | Key::Release          | Screen::Details | nil        | ""        | []                                            | nil
    "q with a pass in flight detaches"           | []                                  | Key::Quit             | Screen::Board   | "demo#10"  | "driving" | []                                            | Outcome::Detached
    "esc in the details goes back to the board"  | [Key::Enter]                        | Key::Escape           | Screen::Board   | "demo#10"  | "driving" | []                                            | nil
    "l in the details opens the log"             | [Key::Enter]                        | Key::Log              | Screen::Log     | nil        | ""        | []                                            | nil
    "o in the details opens the issue"           | [Key::Enter]                        | Key::Open             | Screen::Details | nil        | ""        | ["https://github.com/d3mlabs/demo/issues/10"] | nil
    "O in the details opens the PR"              | [Key::Enter]                        | Key::OpenPullRequest  | Screen::Details | nil        | ""        | ["https://github.com/d3mlabs/demo/pull/110"]  | nil
    "↓ in the details is nothing"                | [Key::Enter]                        | Key::Down             | Screen::Details | nil        | ""        | []                                            | nil
    "h in the details is nothing"                | [Key::Enter]                        | Key::Hold             | Screen::Details | nil        | ""        | []                                            | nil
    "q in the details detaches"                  | [Key::Enter]                        | Key::Quit             | Screen::Details | nil        | ""        | []                                            | Outcome::Detached
    "esc in the log goes back to the details"    | [Key::Enter, Key::Log]              | Key::Escape           | Screen::Details | nil        | ""        | []                                            | nil
    "l in the log is nothing"                    | [Key::Enter, Key::Log]              | Key::Log              | Screen::Log     | nil        | ""        | []                                            | nil
    "o in the log is nothing"                    | [Key::Enter, Key::Log]              | Key::Open             | Screen::Log     | nil        | ""        | []                                            | nil
    "q in the log detaches"                      | [Key::Enter, Key::Log]              | Key::Quit             | Screen::Log     | nil        | ""        | []                                            | Outcome::Detached
  end

  # The plan's root is a row (plans#135; dev#1282): the first frame's cursor is on it.
  test "#{label}: #{key.inspect} on the root row" do
    Given "the board over the pulled files, the cursor where the first frame leaves it: the root"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, = presenter_over(dir, issues: issues)

    When
    presenter.on_key(key)
    frame = view.last_frame

    Then "the root folds as a sub-plan does, opens as one, and takes the plan's marks — a hold written reads held at the key's own frame, its keys offering r (dev#1281)"
    [frame.screen, focused(frame), frame.rows.map(&:ref), frame.footer, view.urls, issues.writes] == [Screen::Board, "plans#1", rows, footer, urls, writes]
    frame.keys == (writes.empty? ? PLAN_KEYS : HELD_PLAN_KEYS)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                            | key                  | rows                                                                 | footer    | urls                                           | writes
    "← folds the root"               | Key::Left            | %w[plans#1 plans#3 demo#30 demo#130]                                 | "driving" | []                                             | []
    "⏎ folds it too"                 | Key::Enter           | %w[plans#1 plans#3 demo#30 demo#130]                                 | "driving" | []                                             | []
    "Space folds it"                 | Key::Space           | %w[plans#1 plans#3 demo#30 demo#130]                                 | "driving" | []                                             | []
    "→ on an open root is nothing"   | Key::Right           | BOARD_ROWS.map(&:first)                                              | "driving" | []                                             | []
    "↑ at the top stays"             | Key::Up              | BOARD_ROWS.map(&:first)                                              | "driving" | []                                             | []
    "o opens the plan's issue"       | Key::Open            | BOARD_ROWS.map(&:first)                                              | "driving" | ["https://github.com/d3mlabs/plans/issues/1"]  | []
    "O is nothing"                   | Key::OpenPullRequest | BOARD_ROWS.map(&:first)                                              | "driving" | []                                             | []
    "h holds the plan"               | Key::Hold            | BOARD_ROWS.map(&:first)                                              | "held plans#1" | []                                        | [[:add, "d3mlabs/plans#1", ["held"]]]
    "x on a plan is refused: no PR"  | Key::Rework          | BOARD_ROWS.map(&:first)                                              | "plans#1 has no open PR to rework" | []                    | []
    "r on a plan neither held nor failed" | Key::Resume     | BOARD_ROWS.map(&:first)                                              | "plans#1 is neither held nor failed, and carries no rework count" | [] | []
  end

  test "a folded root opens again on →, and ← on it then stays: the top of a tree has no plan to go to" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir)

    When
    presenter.on_key(Key::Left)
    presenter.on_key(Key::Left)
    stayed = view.last_frame
    presenter.on_key(Key::Right)

    Then
    stayed.rows.map(&:ref) == %w[plans#1 plans#3 demo#30 demo#130]
    stayed.rows.fetch(0).fold == Dev::Plan::Frame::Fold::Collapsed
    focused(stayed) == "plans#1"
    view.last_frame.rows.map { |row| [row.ref, row.depth, row.fold.serialize] } == BOARD_ROWS
    focused(view.last_frame) == "plans#1"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the root row shows the plan's own hold with its reason, its progress, and a finding about the plan as a subline, not a note under the title" do
    Given "a plan held at its root, with a leaf under it; the driver's check speaks of the plan"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir, plan: leaf_plan(plan_labels: ["held"]), parent: [check("notice", "plan has no milestone", ref_text: "plans#1")])

    When
    presenter.on_key(Key::Enter)

    Then
    view.frames.fetch(0).rows.map { |row| [row.ref, row.mark, row.caption, row.sublines] } == [
      ["plans#1", State::Held, "The plan — 0 of 1", ["↳ held", "i plan has no milestone"]],
      ["demo#10", State::Held, "Base — local:20261223T100000Z-0010", ["↳ held by its plan"]],
    ]
    view.frames.fetch(0).notes == []
    view.frames.fetch(0).title == "#{BOARD_TITLE} · 1 finding (0 failures)"
    view.last_frame.rows.map(&:ref) == ["plans#1"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "r on a held root takes `held` off the plan through the store and says so; the root and the leaf it held read as the readback derives them in the same frame (dev#1281)" do
    Given "a held plan over a leaf no pass has run yet"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new.seed(ref("plans#1"), "held")
    presenter, view, record = presenter_over(dir, plan: leaf_plan(plan_labels: ["held"]), parent: [], issues: issues, parent_runs: [])

    When
    presenter.on_key(Key::Resume)

    Then
    issues.writes == [[:remove, "#{PLANS}#1", "held"]]
    issues.labels(ref("plans#1")) == []
    view.last_frame.footer == "resumed plans#1 — lifted held"
    view.last_frame.rows.map { |row| [row.ref, row.mark, row.sublines] } == [["plans#1", State::Ready, []], ["demo#10", State::Ready, []]]
    record.woken_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the frames: the board derived over the files, the expanded sub-plan's rows, a sub-plan node's details and its log read from the one driver's record (plans#139); a frame is shown per snapshot, per tick and per key, never per event" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir)
    keys = TO_SUB_PLAN + [Key::Right, Key::Down, Key::Down, Key::Down, Key::Enter, Key::Log]

    When
    keys.each { |key| presenter.on_key(key) }
    board, expanded, details, log = view.frames.values_at(0, 5, 9, 10)

    Then "the first frame is the whole board: every row derived under its plan's, the root open with its progress, the sub-plan collapsed with its progress, running off its leaf and with no run of its own"
    view.frames.size == 2 + keys.size
    board.title == BOARD_TITLE
    board.rows.map { |row| [row.ref, row.depth, row.fold.serialize] } == BOARD_ROWS
    board.rows.fetch(0).caption == "The plan — 1 of 2"
    board.rows.fetch(3).caption == "Sub-plan — 1 of 2"
    board.rows.fetch(3).mark == State::Running
    board.keys == PLAN_KEYS
    expanded.rows.map(&:ref) == UNFOLDED_ROWS
    expanded.rows.fetch(3).fold == Dev::Plan::Frame::Fold::Expanded
    details.screen == Screen::Details
    details.title == "demo#22  Second of sub"
    details.facts.map { |fact| [fact.label, fact.text] } == [
      ["state", "⏳ running"], ["plan", "plans#2"], ["pr", "none"],
      ["run", "in_progress · local:20261223T100100Z-0022"], ["", "dispatched 2026-12-23T10:01:00Z"],
      ["log", (Pathname(dir) / "builds" / PARENT_ID / "22.log").to_s], ["worktree", "none"], ["marks", "none"], ["findings", "none"],
    ]
    details.keys == "l log · o open issue · esc back · q detach"
    log.screen == Screen::Log
    log.title == "demo#22  Second of sub — #{Pathname(dir) / "builds" / PARENT_ID / "22.log"}"
    log.text == "second pass begins\nstill going\n"
    log.width == 120
    log.height == 12

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The model is the files', never the stream's (dev#1280).
  test "the rows are derived from the pulled files and the records' runs, not read off the stream: a stream still saying `running` draws the built node the files show, with its PR row" do
    Given "a stream whose last word on demo#10 is a pass in flight; files that show the PR it left"
    dir = Dir.mktmpdir("dev-plan-board-")
    behind = [state("demo#10", "running", plan: "plans#1", title: "Base", run: "local:20261223T100000Z-0010"), dispatch("demo#22", plan: "plans#2", id: DEMO_22_ID)]
    presenter, view, = presenter_over(dir, parent: behind)

    When
    presenter.on_key(Key::Down)
    presenter.on_key(Key::Down)

    Then "demo#10 built, the pass that built it its link; the blocker's plan a row, so its node names no plan beside its title"
    listed(view.frames.fetch(0)) == [
      ["plans#1", State::Running, "The plan — 1 of 2"],
      ["demo#10", State::Built, "Base — local:20261223T100000Z-0010"],
      ["demo#110", Dev::Plan::PullRequest::Standing::Mergeable, "Base: the PR — https://github.com/d3mlabs/demo/pull/110"],
      ["plans#2", State::Running, "Sub-plan — 1 of 2"],
      ["plans#3", State::Built, "Other plan — 1 of 1"],
      ["demo#30", State::Built, "Prereq elsewhere"],
      ["demo#130", Dev::Plan::PullRequest::Standing::Mergeable, "Prereq: the PR — https://github.com/d3mlabs/demo/pull/130"],
    ]
    focused(view.last_frame) == "demo#110"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a board attaching late draws its rows from the pulled files without a `state` event read: a stream of dispatches alone lists the whole build" do
    Given "the files the driver left, and a stream that says nothing of any node"
    dir = Dir.mktmpdir("dev-plan-board-")
    dispatches = [dispatch("demo#10", plan: "plans#1", id: "20261223T100000Z-0010"), dispatch("demo#22", plan: "plans#2", id: DEMO_22_ID)]

    When
    presenter, view, = presenter_over(dir, parent: dispatches)
    (TO_SUB_PLAN + [Key::Right]).each { |key| presenter.on_key(key) }

    Then "every row of the build, the sub-plan's nodes under it"
    view.frames.fetch(0).rows.map { |row| [row.ref, row.depth, row.fold.serialize] } == BOARD_ROWS
    view.last_frame.rows.map(&:ref) == UNFOLDED_ROWS

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a record whose driver predates the pulled files — none under its checkout — draws the stream's rows as the board did before, each tick as the stream then stands" do
    Given "record files and a stream, no plan file anywhere"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir, plan: nil)

    When "the stream says demo#10 is held, and the host ticks"
    presenter.on_event(state("demo#10", "held", plan: "plans#1", title: "Base", reason: "held"))
    presenter.on_tick(ended: false)

    Then "the first frame is the stream's rows, the sub-plan's count off its rows in the same stream; the next follows the stream"
    view.frames.fetch(0).rows.map { |row| [row.ref, row.depth, row.fold.serialize] } ==
      [["demo#10", 0, "leaf"], ["demo#110", 1, "leaf"], ["plans#2", 0, "collapsed"], ["demo#30", 0, "leaf"], ["demo#130", 1, "leaf"]]
    view.frames.fetch(0).rows.fetch(2).caption == "Sub-plan — 1 of 2"
    view.frames.fetch(0).rows.fetch(0).mark == State::Built
    view.last_frame.rows.map(&:ref) == ["demo#10", "plans#2", "demo#30", "demo#130"]
    view.last_frame.rows.fetch(0).mark == State::Held

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a checkout whose pulled files are another plan's — none for the driver's ref — keeps the stream's rows on a snapshot, as a record without files does" do
    Given "plans#3's files under the checkout, a driver of plans#1"
    dir = Dir.mktmpdir("dev-plan-board-")
    pull_files(dir, board_plan, root: "plans#3")
    presenter, view, = presenter_over(dir, plan: nil)

    When "the host sees the files move and the stream speak"
    presenter.on_snapshot
    presenter.on_event(state("demo#10", "held", plan: "plans#1", title: "Base", reason: "held"))
    presenter.on_tick(ended: false)

    Then "the snapshot drew the stream's rows, and the tick after still follows the stream"
    view.frames.fetch(1).rows.map(&:ref) == ["demo#10", "demo#110", "plans#2", "demo#30", "demo#130"]
    view.last_frame.rows.map(&:ref) == ["demo#10", "plans#2", "demo#30", "demo#130"]
    view.last_frame.rows.fetch(0).mark == State::Held

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a `--reach` build's board lists each plan the blockers led into as a top row of its own, its nodes under it — two top rows — and a bare build's the plan's tree alone: #{label}" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")

    When
    _presenter, view, = presenter_over(dir, reach: reach)

    Then
    view.last_frame.rows.map { |row| [row.ref, row.depth] } == rows

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label      | reach | rows
    "--reach"  | true  | [["plans#1", 0], ["demo#10", 1], ["demo#110", 2], ["plans#2", 1], ["plans#3", 0], ["demo#30", 1], ["demo#130", 2]]
    "bare"     | false | [["plans#1", 0], ["demo#10", 1], ["demo#110", 2], ["plans#2", 1]]
  end

  test "a node's details list the marks the node carries — #{label} — the hand's `rework` ask among them, read off the node and no record (plans#128)" do
    Given "demo#10 carrying the labels named, red"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir, plan: plan_with_pull_request(:red, labels: labels), parent: [])

    When
    (TO_LEAF + [Key::Enter]).each { |key| presenter.on_key(key) }

    Then
    view.last_frame.screen == Screen::Details
    view.last_frame.facts.find { |fact| fact.label == "marks" }.text == text
    view.last_frame.facts.none? { |fact| fact.label == "rework" }

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                    | labels               | text
    "no mark"                | []                   | "none"
    "the ask"                | ["rework"]           | "rework"
    "held and the ask"       | ["rework", "held"]   | "held, rework"
    "failed"                 | ["failed"]           | "failed"
  end

  # dev#1335, plans#128: `x` asks a rework through `BoardActs#rework` —
  # the `rework` label on the node, the footer the act's word, the row
  # reading the readback as `h`'s does.

  # A plan of one leaf, demo#10, built on PR 110 in the standing named — 💥 conflicting, ❌ red, ✋ mergeable — or with no PR for nil.
  def plan_with_pull_request(standing, labels: [])
    pull_request = case standing
    when nil then nil
    when :conflicting then demo_pull_request(110, title: "Base: the PR", mergeable: Dev::Plan::PullRequest::Mergeability::Conflicting)
    when :red then demo_pull_request(110, title: "Base: the PR", checks: Dev::Plan::PullRequest::Checks::Failure)
    when :mergeable then demo_pull_request(110, title: "Base: the PR")
    else raise ArgumentError, standing.inspect
    end
    leaf_plan(pull_request: pull_request, labels: labels)
  end

  test "x on #{label} calls the act for the node: the footer its word until the next key, the node's row reading the readback, the label written and the driver woken only when the act wrote (dev#1335)" do
    Given "the board over the plan, the cursor on the row named; the keys line offers x where the act applies"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, record = presenter_over(dir, plan: plan_with_pull_request(standing), parent: [], issues: issues)
    keys.each { |key| presenter.on_key(key) }
    before = view.last_frame

    When
    presenter.on_key(Key::Rework)
    frame = view.last_frame
    presenter.on_key(Key::Down)

    Then
    before.keys == offered
    frame.screen == Screen::Board
    frame.footer == footer
    frame.rows.fetch(1).mark == (written ? State::Rework : before.rows.fetch(1).mark)
    frame.rows.fetch(1).sublines == (written ? [self.class.subline("rework asked")] : before.rows.fetch(1).sublines)
    issues.writes == (written ? [[:add, "#{REPO}#10", ["rework"]]] : [])
    record.woken_at.is_a?(Time) == written
    view.last_frame.footer != footer

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                              | standing     | keys                  | offered                  | footer                            | written
    "a built node's row, its PR 💥"     | :conflicting | TO_LEAF               | REWORK_LEAF_KEYS         | REWORK_ASKED                      | true
    "a built node's row, its PR ❌"     | :red         | TO_LEAF               | REWORK_LEAF_KEYS         | REWORK_ASKED                      | true
    "the PR row of a 💥 PR"             | :conflicting | TO_LEAF + [Key::Down] | REWORK_PULL_REQUEST_KEYS | REWORK_ASKED                      | true
    "the PR row of a ❌ PR"             | :red         | TO_LEAF + [Key::Down] | REWORK_PULL_REQUEST_KEYS | REWORK_ASKED                      | true
    "a node whose PR is ✋, a base"     | :mergeable   | TO_LEAF               | LEAF_KEYS                | NOT_REWORKABLE                     | false
    "the PR row of a ✋ PR"             | :mergeable   | TO_LEAF + [Key::Down] | PULL_REQUEST_KEYS        | NOT_REWORKABLE                     | false
    "a node with no PR"                | nil          | TO_LEAF               | LEAF_KEYS                | "demo#10 has no open PR to rework" | false
    "the plan's root"                  | :conflicting | []                    | PLAN_KEYS                | "plans#1 has no open PR to rework" | false
  end

  test "x asked twice is one label: the second says it is already asked and writes nothing more" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, = presenter_over(dir, plan: plan_with_pull_request(:red), parent: [], issues: issues)
    presenter.on_key(Key::Down)

    When
    presenter.on_key(Key::Rework)
    presenter.on_key(Key::Rework)

    Then
    view.last_frame.footer == "a rework of demo#10 is already asked"
    issues.writes == [[:add, "#{REPO}#10", ["rework"]]]
    issues.labels(ref("demo#10")) == ["rework"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "x whose act the store refuses is the refusal's footer line: nothing written, the rows as they were, the driver not woken" do
    Given "a store that will not answer the node's read"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    plan = plan_with_pull_request(:red)
    presenter, view, record = presenter_over(dir, plan: plan, parent: [], issues: issues)
    presenter.on_key(Key::Down)
    before = view.last_frame
    plan.refuse_next(Dev::Plan::Store::UnreadableError.new("#{DEMO}#10 cannot be read: HTTP 403"))

    When
    presenter.on_key(Key::Rework)

    Then
    view.last_frame.footer == "demo#10 could not be asked to rework — #{DEMO}#10 cannot be read: HTTP 403"
    drawn(view.last_frame) == drawn(before)
    issues.writes == []
    record.woken_at.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "x on a sub-plan's node puts the label on that node: the one driver of the tree reads it there (plans#139)" do
    Given "plans#2's demo#21 built on a conflicting PR"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    conflicting = demo_pull_request(121, title: "First: the PR", mergeable: Dev::Plan::PullRequest::Mergeability::Conflicting)
    plan = board_plan.add("demo#21", title: "First of sub", parent: "plans#2", pull_request: conflicting)
    presenter, view, record = presenter_over(dir, plan: plan, issues: issues)

    When
    (TO_SUB_PLAN + [Key::Right, Key::Down, Key::Rework]).each { |key| presenter.on_key(key) }

    Then
    focused(view.last_frame) == "demo#21"
    view.last_frame.footer == "rework asked for demo#21 — the row follows at the driver's next pass"
    issues.writes == [[:add, "#{REPO}#21", ["rework"]]]
    record.woken_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "x over a driver that ended still asks: the label waits on the node for the next driver, and the keys line offers it" do
    Given "the driver's stream closed by its tally, demo#10 built on a red PR"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, record = presenter_over(dir, plan: plan_with_pull_request(:red), parent: [tally(built: ["demo#10"])], issues: issues)
    presenter.on_key(Key::Down)
    before = view.last_frame

    When
    presenter.on_key(Key::Rework)

    Then
    before.keys == "↑↓ move · ⏎ details · ← → fold · h hold · a assign · u release · x rework · o open link · q detach"
    view.last_frame.footer == REWORK_ASKED
    view.last_frame.rows.fetch(1).mark == State::Rework
    issues.writes == [[:add, "#{REPO}#10", ["rework"]]]
    record.woken_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "on_snapshot replaces the model whole from the files as they now stand: a node built since draws built; a node the refresh dropped gives its details back to the board" do
    Given "the board on demo#22's details"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir)
    (TO_SUB_PLAN + [Key::Right, Key::Down, Key::Down, Key::Down, Key::Enter]).each { |key| presenter.on_key(key) }
    built = board_plan.add("demo#22", title: "Second of sub", parent: "plans#2", pull_request: demo_pull_request(122, title: "Second: the PR"))
    without = FakePlanStore.new
      .add("plans#1", title: "The plan", assignees: [DRIVER_LOGIN])
      .add("demo#10", title: "Base", parent: "plans#1", blocked_by: ["demo#30"], pull_request: demo_pull_request(110, title: "Base: the PR"))
      .add("plans#2", title: "Sub-plan", parent: "plans#1")
      .add("demo#21", title: "First of sub", parent: "plans#2", pull_request: demo_pull_request(121, title: "First: the PR"))
      .add("plans#3", title: "Other plan", assignees: [DRIVER_LOGIN])
      .add("demo#30", title: "Prereq elsewhere", parent: "plans#3", pull_request: demo_pull_request(130, title: "Prereq: the PR"))

    When "the driver's pass refreshes the files twice over"
    pull_files(dir, built)
    presenter.on_snapshot
    after_build = view.last_frame
    pull_files(dir, without)
    presenter.on_snapshot

    Then
    after_build.screen == Screen::Details
    after_build.facts.fetch(0).text == "🛠️ built"
    view.last_frame.screen == Screen::Board
    view.last_frame.rows.map(&:ref) == %w[plans#1 demo#10 demo#110 plans#2 demo#21 demo#121 plans#3 demo#30 demo#130]
    view.last_frame.rows.fetch(3).caption == "Sub-plan — 1 of 1"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the presenter's rows are the orchestrator's: one derivation over the same files and runs, read through the store port on each path" do
    Given "the files and the runs a build left, and the orchestrator that would speak the pass's `state` events over them"
    dir = Dir.mktmpdir("dev-plan-board-")
    records, = records_of(dir)
    pull_files(dir, board_plan)
    reader = Dev::Plan::GraphReader.new(store: Dev::Plan::LocalStore.new(directory: Dev::Plan::Workspace.plans_dir_of(Pathname(dir))))
    runs = records.latest_runs(%w[demo#10 plans#2 demo#21 demo#22 demo#30].map { |text| ref(text) })
    executor = FakePlanExecutor.new
    runs.each { |node, run| executor.seed(node, run) }
    events = []
    orchestrator = Dev::Plan::Orchestrator.new(
      graph_reader: reader, executor: executor, issues: FakeLabelStore.new, listener: ->(event) { events << event },
      driver: Dev::Plan::DriverIdentity.new(login: "operator"), runner: "local",
      watch_tick: 1, reach: true, paused: -> { true }, refresh: ->(_reach) {},
    )

    When
    orchestrator.reconcile(ref("plans#1"))
    spoken = events.select { |event| event.kind == "state" }.map { |event| Dev::Plan::BoardModel::Row.from_h(event.to_h) }
    derived = Dev::Plan::BoardModel.derive(reach: reader.reach(ref("plans#1")), runs: runs, upstream: true)

    Then "the same rows, field for field, in the same order — the plans' own rows, which no pass speaks a `state` for, beside them"
    spoken.map(&:ref) == %w[demo#10 plans#2 demo#21 demo#22 demo#30].map { |text| ref(text) }
    spoken.map { |row| row_facts(row) } == derived.rows.reject(&:top?).map { |row| row_facts(row) }
    derived.rows.select(&:top?).map(&:ref) == [ref("plans#1"), ref("plans#3")]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a frame is computed at the view's size as it stands at each show" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir, size: [12, 120])

    When
    view.resize([30, 60])
    presenter.on_tick(ended: false)

    Then
    view.frames.fetch(0).height == 12
    view.frames.fetch(0).width == 120
    view.last_frame.height == 30
    view.last_frame.width == 60

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # A dispatched driver's node runs on the forge: its run is no record
  # of this machine, so only a stream row carries its page.
  test "O in the details of a node without a PR says so on the footer until the next key; a run's own page stands in for the log (dev#1213) — a board over the stream" do
    Given "a running node whose run is the forge's, a record with no files"
    dir = Dir.mktmpdir("dev-plan-board-")
    run_url = "https://github.com/d3mlabs/demo/actions/runs/777"
    presenter, view, = presenter_over(dir, plan: nil, parent: [state("demo#11", "running", plan: "plans#1", title: "Next", run: run_url)])

    When
    [Key::Enter, Key::OpenPullRequest, Key::Log].each { |key| presenter.on_key(key) }

    Then "the details stay up: there is no local log to view"
    view.frames.fetch(0).rows.fetch(0).caption == "Next — #{run_url}"
    view.frames.fetch(1).keys == "l log · o open issue · esc back · q detach"
    view.frames.fetch(1).facts.find { |fact| fact.label == "run" }.text == run_url
    view.frames.fetch(2).footer == "demo#11 has no PR"
    view.frames.fetch(3).footer == ""
    view.frames.fetch(3).screen == Screen::Details
    view.urls == [run_url]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "on a 🧩 row, Enter opens the comment holding the patch and o the PR (dev#1181)" do
    Given "a leaf built on a PR carrying `workflows-patch`, as its pulled file shows it"
    dir = Dir.mktmpdir("dev-plan-board-")
    patched = demo_pull_request(
      110, title: "Base: the PR", labels: [Dev::Plan::PullRequest::WORKFLOWS_PATCH_LABEL],
      patch_comment: "https://github.com/d3mlabs/demo/issues/10#issuecomment-77",
    )
    presenter, view, = presenter_over(dir, plan: leaf_plan(pull_request: patched), parent: [])

    When
    (TO_LEAF + [Key::Down, Key::Enter, Key::Open]).each { |key| presenter.on_key(key) }

    Then
    view.last_frame.screen == Screen::Board
    focused(view.last_frame) == "demo#110"
    view.last_frame.rows.fetch(2).mark == Dev::Plan::PullRequest::Standing::Patch
    view.urls == ["https://github.com/d3mlabs/demo/issues/10#issuecomment-77", "https://github.com/d3mlabs/demo/pull/110"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The board's acts (dev#1226): the store's writes and the record's
  # flag, each applied to the model in the same call (dev#1281).
  test "h puts `held` on the focused node through the store, the row reads held in the same frame and the footer says so until the next key; the driver is woken" do
    Given "a leaf no pass has run yet"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, record = presenter_over(dir, plan: leaf_plan, parent: [], issues: issues, parent_runs: [])
    TO_LEAF.each { |key| presenter.on_key(key) }
    before = [record.woken_at, view.last_frame.rows.fetch(1).mark, view.last_frame.keys]

    When
    presenter.on_key(Key::Hold)
    presenter.on_tick(ended: false)
    presenter.on_key(Key::Up)

    Then "the row was ready and is held at the key's own frame, its keys line offering r; the wake is touched and holds nothing"
    before == [nil, State::Ready, LEAF_KEYS]
    issues.writes == [[:add, "#{REPO}#10", ["held"]]]
    view.frames.fetch(3).footer == "held demo#10"
    view.frames.fetch(3).rows.fetch(1).mark == State::Held
    view.frames.fetch(3).keys == HELD_LEAF_KEYS
    view.frames.fetch(4).footer == "held demo#10"
    view.frames.fetch(5).footer == "driving — nothing ready: 1 held"
    view.frames.fetch(5).rows.fetch(1).mark == State::Held
    record.woken_at.is_a?(Time)
    record.wake_path.size.zero?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # What the store answers is what the row derives from (dev#1281): the
  # readback's labels onto the node, every row derived again.
  test "#{label}: the key's frame shows the row as the readback derives it, the footer the act's word; the driver is woken on a write alone" do
    Given "the leaf's file and the store both carrying the marks, no pass run yet; under `blocked`, a sibling the leaf waits on"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried)
    plan = leaf_plan(labels: carried, blocked_by: blocked ? ["demo#11"] : [])
    plan.add("demo#11", title: "Blocker", parent: "plans#1") if blocked
    presenter, view, record = presenter_over(dir, plan: plan, parent: [], issues: issues, parent_runs: [])
    TO_LEAF.each { |earlier| presenter.on_key(earlier) }
    before = view.last_frame.rows.fetch(1)

    When
    presenter.on_key(key)
    row = view.last_frame.rows.fetch(1)

    Then
    [before.ref, before.mark] == ["demo#10", was]
    issues.writes == writes
    view.last_frame.footer == footer
    [row.mark, row.sublines] == [drawn, sublines]
    record.woken_at.is_a?(Time) == !writes.empty?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                                 | key         | carried            | blocked | was           | writes                    | drawn          | sublines                                        | footer
    "h on a ready node"                   | Key::Hold   | []                 | false   | State::Ready  | HOLD_WRITE                | State::Held    | [subline("held")]                               | "held demo#10"
    "r lifts held: the node is ready"     | Key::Resume | ["held", "ai"]     | false   | State::Held   | LIFT_HELD                 | State::Ready   | []                                              | "resumed demo#10 — lifted held"
    "r clears failed"                     | Key::Resume | ["failed"]         | false   | State::Failed | CLEAR_FAILED              | State::Ready   | []                                              | "resumed demo#10 — cleared failed"
    "r lifts both"                        | Key::Resume | ["failed", "held"] | false   | State::Held   | LIFT_HELD + CLEAR_FAILED  | State::Ready   | []                                              | "resumed demo#10 — lifted held and cleared failed"
    "r on a blocked node derives blocked" | Key::Resume | ["held"]           | true    | State::Held   | LIFT_HELD                 | State::Blocked | [subline("blocked by d3mlabs/demo#11 (ready)")] | "resumed demo#10 — lifted held"
    "r with neither: no write"            | Key::Resume | ["ai"]             | false   | State::Ready  | []                        | State::Ready   | []                                              | "demo#10 is neither held nor failed, and carries no rework count"
  end

  test "a refused label write is the footer's line for the redraw, never a crash, and changes no row nor the wake: #{label}" do
    Given "a store in the posture, the row drawn held by the files whatever the labels say"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried)
    posture.call(issues)
    presenter, view, record = presenter_over(dir, plan: leaf_plan(labels: ["held"]), parent: [], issues: issues)
    TO_LEAF.each { |earlier| presenter.on_key(earlier) }

    When
    presenter.on_key(key)

    Then
    view.last_frame.footer == footer
    view.last_frame.rows.fetch(1).mark == State::Held
    record.woken_at.nil?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                           | key         | carried  | posture                     | footer
    "gh refuses the hold"           | Key::Hold   | []       | ->(store) { store.refuse! } | "demo#10 could not be held — gh api repos/d3mlabs/demo/issues/10/labels failed (POST): HTTP 403"
    "gh refuses the resume"         | Key::Resume | ["held"] | ->(store) { store.refuse! } | "demo#10 could not be resumed — gh api repos/d3mlabs/demo/issues/10/labels failed (DELETE): HTTP 403"
    "the readback still carries it" | Key::Resume | ["held"] | ->(store) { store.stick! }  | "demo#10 still carries `held` after the write"
    "the hold's readback lacks it"  | Key::Hold   | []       | ->(store) { store.stick! }  | "demo#10 does not carry `held` after the write"
  end

  test "h on a node already held writes nothing, wakes nothing and says so: one implementation with `dev plan hold` (dev#1278)" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new.seed(ref("demo#10"), "held")
    presenter, view, record = presenter_over(dir, plan: leaf_plan(labels: ["held"]), parent: [], issues: issues)
    TO_LEAF.each { |key| presenter.on_key(key) }

    When
    presenter.on_key(Key::Hold)

    Then
    issues.writes == []
    view.last_frame.footer == "demo#10 is already held"
    record.woken_at.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a board over the stream's rows — a record from before the pulled files — takes a hold's word and wakes the driver, the row the stream's until its next pass" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, record = presenter_over(dir, plan: nil, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base")], issues: issues)

    When
    presenter.on_key(Key::Hold)

    Then
    issues.writes == [[:add, "#{REPO}#10", ["held"]]]
    view.last_frame.footer == "held demo#10"
    view.last_frame.rows.fetch(0).mark == State::Ready
    record.woken_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "h and r on a PR row write nothing" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, = presenter_over(dir, issues: issues)

    When
    (TO_LEAF + [Key::Down, Key::Hold, Key::Resume]).each { |key| presenter.on_key(key) }

    Then
    issues.writes == []
    view.last_frame.keys == "↑↓ move · ⏎ open · ← → fold · p pause · f refresh · o open link · q detach"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "p sets the record's flag and the footer reads paused in the same frame; b lifts it and the footer reads driving; each wakes the driver, and the stream's `pause` changes nothing" do
    Given "a driver that has said it drives; the stream confirms each press on the next tick, as a pass would"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, record = presenter_over(dir, plan: leaf_plan, parent: [pause_event(false)])
    confirm = lambda do
      presenter.on_event(pause_event(record.paused?))
      presenter.on_tick(ended: false)
    end

    When
    presenter.on_key(Key::Pause)
    woken_by_pause = record.woken_at
    confirm.call
    presenter.on_key(Key::Build)
    confirm.call

    Then
    view.frames.fetch(2).footer == PAUSED
    view.frames.fetch(2).keys == PAUSED_PLAN_KEYS
    view.frames.fetch(3).footer == PAUSED
    view.frames.fetch(4).footer == "driving"
    view.frames.fetch(4).keys == PLAN_KEYS
    view.frames.fetch(5).footer == "driving"
    !record.paused?
    woken_by_pause.is_a?(Time)
    record.woken_at >= woken_by_pause
    record.wake_path.size.zero?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "f touches the record's wake and changes nothing else: no write, no row, no footer" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, record = presenter_over(dir, plan: leaf_plan, parent: [], issues: issues)
    before = view.last_frame

    When
    presenter.on_key(Key::Refresh)
    after = view.last_frame

    Then
    record.woken_at.is_a?(Time)
    record.wake_path.size.zero?
    !record.paused?
    issues.writes == []
    [after.footer, after.keys, listed(after)] == [before.footer, before.keys, listed(before)]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "f on a record whose directory is gone is the footer's word, never a crash" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, record = presenter_over(dir, plan: leaf_plan, parent: [])
    FileUtils.rm_rf(record.dir)

    When
    presenter.on_key(Key::Refresh)

    Then
    view.last_frame.footer.start_with?("the driver of plans#1 could not be woken — No such file or directory")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#139, *driving is claiming* (dev#1296): `b` is the same act as
  # `dev plan build` — the claim when the plan is nobody's, said on the
  # footer; another identity's plan refused naming them.
  test "b on a plan nobody drives claims it for the record's identity and lifts its hold: the footer says the claim, the store reads the assignee, the flag lifts" do
    Given "an opened plan — held, unassigned — whose driver started paused"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new.seed(ref("plans#1"), "held")
    presenter, view, record = presenter_over(dir, plan: leaf_plan(assignees: [], plan_labels: ["held"]), parent: [pause_event(true)], issues: issues)
    record.pause
    presenter.on_snapshot
    before = view.last_frame

    When
    presenter.on_key(Key::Build)

    Then "the rows read the readbacks in the same frame: the hold gone, as the driver's next pass will derive them"
    view.last_frame.footer == "driving plans#1 — claimed for `operator` and lifted held"
    issues.writes == [[:assign, "#{PLANS}#1", "operator"], [:remove, "#{PLANS}#1", "held"]]
    issues.assignees(ref("plans#1")) == ["operator"]
    !record.paused?
    record.woken_at.is_a?(Time)
    before.rows.any? { |row| row.mark == Dev::Plan::State::Held }
    view.last_frame.rows.none? { |row| row.mark == Dev::Plan::State::Held }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "b on a plan another identity drives is refused on the footer, naming the login; nothing written, the flag standing" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, record = presenter_over(dir, plan: leaf_plan(assignees: ["alice"]), parent: [pause_event(true)], issues: issues)
    record.pause
    presenter.on_snapshot

    When
    presenter.on_key(Key::Build)

    Then
    view.last_frame.footer == "plans#1 is driven by `alice`"
    view.last_frame.keys == PAUSED_PLAN_KEYS
    issues.writes == []
    record.paused?
    record.woken_at.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#139, *driving is claiming* (dev#1300), *the driver is a column,
  # not a state* (dev#1383): `open` claims nothing — over another
  # identity's plan the board observes, over nobody's the footer says
  # `b` claims. Observe mode is no flag: every row carries its driver
  # in the column and is dimmed when it is not the record's identity,
  # its state its own, and the footer reads the same fact.
  test "open over a plan another identity drives is observe mode: every node a ready row naming them in the driver column, dimmed, the footer naming the owner, " \
       "b refused naming them, h and r still the label's writes" do
    Given "alice's plan, opened paused"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, record = presenter_over(dir, plan: leaf_plan(assignees: ["alice"]), parent: [pause_event(true)], issues: issues, parent_runs: [])
    record.pause
    presenter.on_snapshot
    opened = view.last_frame

    When
    presenter.on_key(Key::Build)
    refused = view.last_frame
    presenter.on_key(Key::Down)
    moved = view.last_frame
    presenter.on_key(Key::Hold)
    held = view.last_frame
    presenter.on_key(Key::Resume)
    resumed = view.last_frame

    Then "the rows derive as the driver's pass derives them, alice in every driver column and every row dimmed; the footer is the owner until a key speaks, and again after"
    listed(opened) == [["plans#1", State::Ready, "The plan — 0 of 1"], ["demo#10", State::Ready, "Base"]]
    opened.rows.map(&:driver) == ["alice", "alice"]
    opened.rows.map(&:dimmed) == [true, true]
    opened.rows.map(&:sublines) == [[], []]
    opened.footer == "observing — #{Dev::Plan::DriverIdentity.new(login: "alice").caption}, nothing dispatched here"
    opened.footer == "observing — driver alice, nothing dispatched here"
    opened.keys == PAUSED_PLAN_KEYS
    refused.footer == "plans#1 is driven by `alice`"
    moved.footer == opened.footer
    held.rows.fetch(1).mark == State::Held
    held.rows.fetch(1).dimmed
    held.footer == "held demo#10"
    resumed.rows.fetch(1).mark == State::Ready
    resumed.rows.fetch(1).dimmed
    resumed.footer == "resumed demo#10 — lifted held"
    issues.writes == HOLD_WRITE + LIFT_HELD
    issues.assignees(ref("plans#1")) == []
    record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "open over a plan nobody drives starts paused with the footer saying b claims and drives; the leaf a ready row with — in the driver column, dimmed" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, record = presenter_over(dir, plan: leaf_plan(assignees: []), parent: [pause_event(true)], parent_runs: [])
    record.pause

    When
    presenter.on_snapshot

    Then
    view.last_frame.footer == "no driver — b claims and drives"
    view.last_frame.keys == PAUSED_PLAN_KEYS
    listed(view.last_frame) == [["plans#1", State::Ready, "The plan — 0 of 1"], ["demo#10", State::Ready, "Base"]]
    view.last_frame.rows.map(&:driver) == [Dev::Plan::DriverIdentity::NONE_CELL, Dev::Plan::DriverIdentity::NONE_CELL]
    view.last_frame.rows.map(&:dimmed) == [true, true]
    view.last_frame.rows.fetch(1).sublines == []
    record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "open over the identity's own plan: the login in every driver column, no row dimmed" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, _record = presenter_over(dir, plan: leaf_plan(assignees: [DRIVER_LOGIN]), parent: [pause_event(false)], parent_runs: [])

    When
    presenter.on_snapshot

    Then
    listed(view.last_frame) == [["plans#1", State::Ready, "The plan — 0 of 1"], ["demo#10", State::Ready, "Base"]]
    view.last_frame.rows.map(&:driver) == [DRIVER_LOGIN, DRIVER_LOGIN]
    view.last_frame.rows.map(&:dimmed) == [false, false]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "b over a record from before the identity was kept has nothing to claim with, and says so; the flag standing" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, parent: [pause_event(true)], identity: nil)
    pull_files(dir, leaf_plan(assignees: []))
    view = FakeBoardView.new(size: [12, 120])
    presenter = Dev::Plan::BoardPresenter.new(view: view, record: record, acts: Dev::Plan::BoardActs.new(issues: FakeLabelStore.new, store: FakePlanStore.new), records: records)
    feed(presenter, record)
    presenter.on_snapshot
    presenter.on_tick(ended: false)
    record.pause

    When
    presenter.on_key(Key::Build)

    Then
    view.last_frame.footer == "cannot build — this driver's record names no identity to claim plans#1 for; `dev plan open plans#1 --local` starts one that does"
    record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "b over rows read off the stream — no plan files pulled — has no driver to read, and says so" do
    Given "a record whose driver predates the files"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, record = presenter_over(dir, plan: nil, parent: [pause_event(true)])
    record.pause

    When
    presenter.on_key(Key::Build)

    Then
    view.last_frame.footer == "cannot build — no plan files to read plans#1's driver from; `f` refreshes them"
    record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#139, *the driver is the assignee* (dev#1299): `a` hands the
  # focused row's issue to the org's build user and `u` releases its
  # driver — `BoardActs#assign` and `#release`, the assignee writes and
  # their readbacks onto the model, the hold untouched either way.
  test "a on a held plan's root hands the plan to the build user: the footer says so, the store reads the assignee beside its owner, the hold stands, the driver is woken" do
    Given "alice's plan, held"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new.seed(ref("plans#1"), "held")
    issues.seed_assignee(ref("plans#1"), "alice")
    presenter, view, record = presenter_over(dir, plan: leaf_plan(assignees: ["alice"], plan_labels: ["held"]), issues: issues)
    before = view.last_frame

    When
    presenter.on_key(Key::Assign)

    Then "one write, of the assignee — no label touched — and the rows still held; the keys line still offers r"
    view.last_frame.footer == "handed plans#1 to `#{BUILD_USER}`"
    issues.writes == [[:assign, "#{PLANS}#1", BUILD_USER]]
    issues.assignees(ref("plans#1")) == ["alice", BUILD_USER]
    issues.labels(ref("plans#1")) == ["held"]
    before.rows.all? { |row| row.mark == State::Held }
    view.last_frame.rows.all? { |row| row.mark == State::Held }
    view.last_frame.keys == HELD_PLAN_KEYS
    record.woken_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "u on a node handed to the build user releases it, then u on the root releases the operator: each said on the footer, each an unassign read back" do
    Given "the operator's plan; demo#10 handed to the build user, its own driver"
    dir = Dir.mktmpdir("dev-plan-board-")
    plan = FakePlanStore.new
      .add("plans#1", title: "The plan", assignees: [DRIVER_LOGIN])
      .add("demo#10", title: "Base", parent: "plans#1", assignees: [BUILD_USER])
    issues = FakeLabelStore.new
    issues.seed_assignee(ref("plans#1"), DRIVER_LOGIN)
    issues.seed_assignee(ref("demo#10"), BUILD_USER)
    presenter, view, record = presenter_over(dir, plan: plan, issues: issues)

    When
    presenter.on_key(Key::Down)
    presenter.on_key(Key::Release)
    node_released = view.last_frame
    presenter.on_key(Key::Up)
    presenter.on_key(Key::Release)

    Then
    node_released.footer == "released demo#10 from `#{BUILD_USER}`"
    view.last_frame.footer == "released plans#1 from `#{DRIVER_LOGIN}`"
    issues.writes == [[:unassign, "#{DEMO}#10", BUILD_USER], [:unassign, "#{PLANS}#1", DRIVER_LOGIN]]
    issues.assignees(ref("demo#10")) == []
    issues.assignees(ref("plans#1")) == []
    record.woken_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "#{key.inspect} over rows read off the stream — no plan files pulled — has no assignees to read, and says what pulls them" do
    Given "a record whose driver predates the files"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, = presenter_over(dir, plan: nil, issues: issues)
    row = focused(view.last_frame)

    When
    presenter.on_key(key)

    Then
    view.last_frame.footer == "cannot #{verb} — no plan files to read #{row}'s assignees from; `f` refreshes them"
    issues.writes == []

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    key          | verb
    Key::Assign  | "assign"
    Key::Release | "release"
  end

  test "b with a failure finding standing is refused: the footer counts the failures and points at the ✗ rows; the flag stays — #{failures.size} failure(s)" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    stream = failures.map { |message| check("failure", message) } + [pause_event(true)]
    presenter, view, record = presenter_over(dir, plan: leaf_plan, parent: stream)
    record.pause

    When
    presenter.on_key(Key::Build)

    Then
    view.last_frame.footer == footer
    view.last_frame.title == "#{BOARD_TITLE} · #{failures.size} finding#{failures.size == 1 ? "" : "s"} (#{failures.size} failure#{failures.size == 1 ? "" : "s"})"
    record.paused?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    failures | footer
    ["depends on demo#99, which is not a node of the plan", "a cycle: demo#10 → demo#11 → demo#10"] | "cannot build — 2 failures, ✗ rows"
    ["orphan dependency"] | "cannot build — 1 failure, ✗ rows"
  end

  test "a record write whose readback disagrees is the footer's line, the flag as the record reads it, the driver not woken: b on a flag the removal cannot take (dev#1278)" do
    Given "a paused driver whose flag is a directory: the removal leaves it; the snapshot read the flag"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, record = presenter_over(dir, plan: leaf_plan, parent: [pause_event(true)])
    record.paused_path.mkpath
    presenter.on_snapshot

    When
    presenter.on_key(Key::Build)
    presenter.on_tick(ended: false)

    Then "the refusal is the footer until the next key; the keys line still offers b, the flag standing"
    view.frames.fetch(2).footer == PAUSED
    view.frames.fetch(3).footer == "plans#1 is still paused after the write"
    view.frames.fetch(3).keys == PAUSED_PLAN_KEYS
    view.frames.fetch(4).footer == "plans#1 is still paused after the write"
    view.frames.fetch(4).keys == PAUSED_PLAN_KEYS
    record.paused?
    record.woken_at.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a board over a finished build titles it finished, the tally its footer, and says nothing on q; a sub-plan's nodes are rows from the files" do
    Given "the driver's stream closed by its tally, no pass of the sub-plan's leaf dispatched"
    dir = Dir.mktmpdir("dev-plan-board-")
    ended = parent_stream.reject { |event| event["event"] == "dispatch" && event["id"] == DEMO_22_ID }
    presenter, view, = presenter_over(dir, parent: ended + [tally(built: ["demo#10"])])

    When
    (TO_SUB_PLAN + [Key::Right]).each { |key| presenter.on_key(key) }
    outcome = presenter.on_key(Key::Quit)

    Then
    outcome == Outcome::Detached
    view.last_frame.title == "finished · 20261223T100000Z-0001"
    view.last_frame.footer == "tally — built: demo#10"
    view.last_frame.rows.map(&:ref) == UNFOLDED_ROWS
    view.last_frame.rows.fetch(3).caption == "Sub-plan — 1 of 2"
    view.last_frame.rows.fetch(3).mark == State::Ready
    view.last_frame.keys == "↑↓ move · ⏎ fold · ← → fold · h hold · a assign · u release · o open link · q detach"
    presenter.parting_lines(outcome, width: 80) == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a board over a build whose driver died without a tally reads abandoned, and says so where the tally would be" do
    Given "a record whose driver's pid is one that has exited"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir, pid: gone_pid)

    When
    outcome = presenter.on_key(Key::Quit)

    Then "nothing to stop: q detaches, saying how to come back"
    outcome == Outcome::Detached
    view.last_frame.title == "abandoned · 20261223T100000Z-0001"
    view.last_frame.footer == "abandoned — the driver died without a tally"
    presenter.parting_lines(outcome, width: 80) ==
      ["{{i}} detached — the driver keeps building; `dev plan watch #{PLANS}#1` re-attaches, `dev plan watch` lists this machine's builds."]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a tick told the driver ended answers Ended, the frame shown; a tick that is not answers nothing" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, record = presenter_over(dir)
    presenter.on_event(tally(built: ["demo#10"]))

    When
    going_on = presenter.on_tick(ended: false)
    ended = presenter.on_tick(ended: true)

    Then
    going_on.nil?
    ended == Outcome::Ended
    view.frames.size == 4
    view.last_frame.footer == "tally — built: demo#10"
    presenter.parting_lines(ended, width: 80) == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The `q` rule (dev#1227): with nothing in flight, `q` stops the driver
  # as `dev plan stop` would and stays for its tally.
  test "q with nothing in flight stops the driver: the interrupt sent, the keys after it waiting, the board held to the tally and the tally the parting word" do
    Given "a stand-in the interrupt ends; the tally lands on the stream as the real driver's stop path writes it"
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, record = presenter_over(dir, plan: leaf_plan, parent: [], issues: issues)

    When
    on_q = presenter.on_key(Key::Quit)
    stopping = presenter.stopping?
    after_q = [Key::Hold, Key::Build, Key::Hold].map { |key| presenter.on_key(key) }
    sleep(0.02) while record.alive?
    record.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{PLANS}#1", states: { ref("demo#10") => State::Built }))
    presenter.on_event(record.events_after(0).fetch(0).fetch(-1))
    outcome = presenter.on_tick(ended: !record.alive?)

    Then "the frame after q says so on the footer; nothing pressed after q reached the store or the flag; the tally is the one line"
    on_q.nil?
    stopping
    after_q == [nil, nil, nil]
    outcome == Outcome::Stopped
    view.frames.fetch(2).footer == "stopping the driver — nothing in flight; its tally follows"
    view.last_frame.title == "finished · 20261223T100000Z-0001"
    issues.writes == []
    !record.paused?
    presenter.parting_lines(outcome, width: 80) == ["tally — built: demo#10"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "q with nothing in flight over a driver that dies without a tally ends the sitting as stopped, naming the log" do
    Given "a stand-in driver the interrupt ends without a word"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, _view, record = presenter_over(dir, plan: leaf_plan, parent: [])

    When
    presenter.on_key(Key::Quit)
    sleep(0.02) while record.alive?
    outcome = presenter.on_tick(ended: presenter.stopping? && !record.alive?)

    Then
    outcome == Outcome::Stopped
    presenter.parting_lines(outcome, width: nil) == ["{{x}} the driver of #{PLANS}#1 ended without a tally — its log: #{record.driver_log_path}"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "q whose interrupt finds the driver already gone — ended between the look and the signal — is read as gone on the next tick, never a crash" do
    Given "a stand-in the interrupt misses (the signal's answer is no such process), gone by the next tick"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, _view, record = presenter_over(dir, plan: leaf_plan, parent: [])
    Dev::Plan::DriverProcess.stubs(:interrupt).with(record.driver.pid).raises(Errno::ESRCH)

    When
    presenter.on_key(Key::Quit)
    end_stand_in(record.driver.pid)
    sleep(0.02) while record.alive?
    outcome = presenter.on_tick(ended: presenter.stopping? && !record.alive?)

    Then
    outcome == Outcome::Stopped
    presenter.parting_lines(outcome, width: 80) == ["{{x}} the driver of #{PLANS}#1 ended without a tally — its log: #{record.driver_log_path}"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "q stops nothing and detaches when #{label}: the driver is left as it was" do
    Given "demo#10 in the state named — its run in the record, its PR in the file — the tally after it when the build is over, the driver alive or gone"
    dir = Dir.mktmpdir("dev-plan-board-")
    stream = [(tally(built: ["demo#10"]) if over)].compact
    presenter, _view, record = presenter_over(
      dir, plan: leaf_plan(pull_request: pr), parent: stream, pid: alive ? stand_in_driver : gone_pid,
      runs: [run_record("demo#10", id: "20261223T100000Z-0010", status: run_status)],
    )

    When
    outcome = presenter.on_key(Key::Quit)

    Then
    outcome == Outcome::Detached
    !presenter.stopping?
    record.alive? == alive
    presenter.parting_lines(outcome, width: 80).size == (said ? 1 : 0)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                          | run_status                            | pr                                               | over  | alive | said
    "a pass is in flight"          | Dev::Plan::Run::Status::InProgress    | nil                                              | false | true  | true
    "a pass is queued"             | Dev::Plan::Run::Status::Queued        | nil                                              | false | true  | true
    "the build is over"            | Dev::Plan::Run::Status::Completed     | demo_pull_request(110, title: "Base: the PR")    | true  | true  | false
    "the driver is already gone"   | Dev::Plan::Run::Status::Completed     | nil                                              | false | false | true
  end
end
