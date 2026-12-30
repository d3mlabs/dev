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

# The board's presenter (plans#135, *MVP with a passive view*): every
# key's rule, over a recorded stream handed to it event by event as the
# host would and a FakeBoardView that keeps the frames shown — no
# terminal, no lines. What is asserted is the frame's fields: which
# screen, which row the cursor is on, the footer, the pages opened.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BoardPresenterTest < Minitest::Test
  include BoardStreamFixtures

  Key = Dev::Plan::Key
  Screen = Dev::Plan::Frame::Screen
  Outcome = Dev::Plan::BoardPresenter::Outcome
  BOARD_TITLE = "plans#1 · running · 20261223T100000Z-0001"
  LEAF_KEYS = "↑↓ move · ⏎ details · ← → fold · h hold · p pause · o open link · q detach"
  DETAILS_KEYS = "l log · o open issue · O open PR · esc back · q detach"
  PAUSED = "paused — nothing dispatched until b"

  # A presenter over real record files: the parent's stream and the
  # sub-plan driver's handed over as the host tails them, then one
  # tick, so the first frame shown is the board whole. The keys act
  # (dev#1278) over the label store given — an empty one by default.
  def presenter_over(dir, parent: parent_stream, child: child_stream, pid: stand_in_driver, issues: FakeLabelStore.new, size: [12, 120])
    records, record = records_of(dir, parent: parent, child: child, pid: pid)
    view = FakeBoardView.new(size: size)
    presenter = Dev::Plan::BoardPresenter.new(view: view, record: record, acts: Dev::Plan::BoardActs.new(issues: issues))
    feed(presenter, record)
    feed(presenter, records.record(CHILD_ID)) if child
    presenter.on_tick(ended: false)
    [presenter, view, record]
  end

  # @return [void] every event of the record's stream into the presenter, as the host hands them
  def feed(presenter, record)
    record.events_after(0).fetch(0).each { |event| presenter.on_event(event, record: record) }
  end

  # @return [String, nil] the ref of the row the cursor is on, in a board frame
  def focused(frame)
    frame.rows.find(&:focused)&.ref
  end

  test "#{label}: #{key.inspect} on the #{setup.empty? ? "board" : "screen after #{setup.map(&:serialize).join(", ")}"}" do
    Given "the board over the two streams, the keys before pressed"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir)
    setup.each { |earlier| presenter.on_key(earlier) }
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
    "↑ at the top stays"                         | []                                  | Key::Up               | Screen::Board   | "demo#10"  | "driving" | []                                            | nil
    "↓ moves onto the PR row"                    | []                                  | Key::Down             | Screen::Board   | "demo#110" | "driving" | []                                            | nil
    "→ on a leaf is nothing"                     | []                                  | Key::Right            | Screen::Board   | "demo#10"  | "driving" | []                                            | nil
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
    "h holds the node, the footer says so"       | []                                  | Key::Hold             | Screen::Board   | "demo#10"  | "held demo#10 — the row follows at the driver's next pass" | [] | nil
    "h on a PR row is nothing"                   | [Key::Down]                         | Key::Hold             | Screen::Board   | "demo#110" | "driving" | []                                            | nil
    "r on a node neither held nor failed"        | []                                  | Key::Resume           | Screen::Board   | "demo#10"  | "demo#10 is neither held nor failed" | []                 | nil
    "p pauses the driver at once"                | []                                  | Key::Pause            | Screen::Board   | "demo#10"  | PAUSED    | []                                            | nil
    "b lifts the pause"                          | [Key::Pause]                        | Key::Build            | Screen::Board   | "demo#10"  | "driving" | []                                            | nil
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

  test "the frames: the board over both streams, the expanded sub-plan's rows, a child node's details and its log read from the sub-plan driver's record; a frame is shown per tick and per key, never per event" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir)
    keys = [Key::Down, Key::Down, Key::Right, Key::Down, Key::Down, Key::Down, Key::Enter, Key::Log]

    When
    keys.each { |key| presenter.on_key(key) }
    board, expanded, details, log = view.frames.values_at(0, 3, 7, 8)

    Then "the first frame is the whole board: every event of both streams in, the sub-plan collapsed with its progress"
    view.frames.size == 1 + keys.size
    board.title == BOARD_TITLE
    board.rows.map { |row| [row.ref, row.depth, row.fold.serialize] } ==
      [["demo#10", 0, "leaf"], ["demo#110", 1, "leaf"], ["plans#2", 0, "collapsed"], ["demo#30", 0, "leaf"], ["demo#130", 1, "leaf"]]
    board.rows.fetch(2).caption == "Sub-plan — 1 of 2 — local:#{CHILD_ID}"
    board.keys == LEAF_KEYS
    expanded.rows.map(&:ref) == ["demo#10", "demo#110", "plans#2", "demo#21", "demo#121", "demo#22", "demo#30", "demo#130"]
    expanded.rows.fetch(2).fold == Dev::Plan::Frame::Fold::Expanded
    details.screen == Screen::Details
    details.title == "demo#22  Second of sub"
    details.facts.map { |fact| [fact.label, fact.text] } ==
      [["state", "⏳ running"], ["plan", "plans#2"], ["pr", "none"], ["run", "local:20261223T100100Z-0022"], ["findings", "none"]]
    details.keys == "l log · o open issue · esc back · q detach"
    log.screen == Screen::Log
    log.title == "demo#22  Second of sub — #{Pathname(dir) / "builds" / CHILD_ID / "22.log"}"
    log.text == "second pass begins\nstill going\n"
    log.width == 120
    log.height == 12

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

  test "O in the details of a node without a PR says so on the footer until the next key; a run's own page stands in for the log (dev#1213)" do
    Given "a running node whose run is the forge's"
    dir = Dir.mktmpdir("dev-plan-board-")
    run_url = "https://github.com/d3mlabs/demo/actions/runs/777"
    presenter, view, = presenter_over(dir, parent: [state("demo#11", "running", plan: "plans#1", title: "Next", run: run_url)], child: nil)

    When
    [Key::Enter, Key::OpenPullRequest, Key::Log].each { |key| presenter.on_key(key) }

    Then "the details stay up: there is no local log to view"
    view.frames.fetch(1).keys == "l log · o open issue · esc back · q detach"
    view.frames.fetch(2).footer == "demo#11 has no PR"
    view.frames.fetch(3).footer == ""
    view.frames.fetch(3).screen == Screen::Details
    view.urls == [run_url]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "on a 🧩 row, Enter opens the comment holding the patch and o the PR (dev#1181)" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    stream = [state("demo#10", "built", plan: "plans#1", title: "Base", pull_request: patched_pull_request(110, title: "Base: the PR"))]
    presenter, view, = presenter_over(dir, parent: stream, child: nil)

    When
    [Key::Down, Key::Enter, Key::Open].each { |key| presenter.on_key(key) }

    Then
    view.last_frame.screen == Screen::Board
    focused(view.last_frame) == "demo#110"
    view.urls == ["https://github.com/d3mlabs/demo/issues/10#issuecomment-77", "https://github.com/d3mlabs/demo/pull/110"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The board's acts (dev#1226): the store's writes and the record's flag.
  test "h puts `held` on the focused node through the store and says so on the footer until the next key; the row follows the stream, not the key" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, = presenter_over(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base")], child: nil, issues: issues)

    When
    presenter.on_key(Key::Hold)
    presenter.on_tick(ended: false)
    presenter.on_key(Key::Down)

    Then
    issues.writes == [[:add, "#{REPO}#10", ["held"]]]
    view.frames.fetch(1).footer == "held demo#10 — the row follows at the driver's next pass"
    view.frames.fetch(2).footer == "held demo#10 — the row follows at the driver's next pass"
    view.frames.fetch(3).footer == "driving"
    view.frames.fetch(3).rows.fetch(0).mark == Dev::Plan::State::Ready

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "r takes every mark the node carries off it — #{label}" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried)
    presenter, view, = presenter_over(dir, parent: [state("demo#10", row_state, plan: "plans#1", title: "Base")], child: nil, issues: issues)

    When
    presenter.on_key(Key::Resume)

    Then
    issues.writes == removed.map { |name| [:remove, "#{REPO}#10", name] }
    issues.labels(ref("demo#10")) == left
    view.last_frame.footer == footer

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
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried)
    posture.call(issues)
    presenter, view, = presenter_over(dir, parent: [state("demo#10", "held", plan: "plans#1", title: "Base")], child: nil, issues: issues)

    When
    presenter.on_key(key)

    Then
    view.last_frame.footer == footer
    view.last_frame.rows.fetch(0).mark == Dev::Plan::State::Held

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
    issues = FakeLabelStore.new.seed(ref("demo#10"), "held")
    presenter, view, = presenter_over(dir, parent: [state("demo#10", "held", plan: "plans#1", title: "Base")], child: nil, issues: issues)

    When
    presenter.on_key(Key::Hold)

    Then
    issues.writes == []
    view.last_frame.footer == "demo#10 is already held"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "h and r on a PR row write nothing" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    issues = FakeLabelStore.new
    presenter, view, = presenter_over(dir, child: nil, issues: issues)

    When
    [Key::Down, Key::Hold, Key::Resume].each { |key| presenter.on_key(key) }

    Then
    issues.writes == []
    view.last_frame.keys == "↑↓ move · ⏎ open · ← → fold · p pause · o open link · q detach"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "p sets the record's flag and the footer reads paused at once; b lifts it; the stream's `pause` event then confirms what the key set" do
    Given "a driver that has said it drives; the stream confirms each press on the next tick, as a pass would"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, record = presenter_over(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base"), pause_event(false)], child: nil)
    confirm = lambda do
      presenter.on_event(pause_event(record.paused?), record: record)
      presenter.on_tick(ended: false)
    end

    When
    presenter.on_key(Key::Pause)
    confirm.call
    presenter.on_key(Key::Build)
    confirm.call

    Then
    view.frames.fetch(1).footer == PAUSED
    view.frames.fetch(1).keys == "↑↓ move · ⏎ details · ← → fold · h hold · b build · o open link · q detach"
    view.frames.fetch(2).footer == PAUSED
    view.frames.fetch(3).footer == "driving"
    view.frames.fetch(3).keys == LEAF_KEYS
    view.frames.fetch(4).footer == "driving"
    !record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "b with a failure finding standing is refused: the footer counts the failures and points at the ✗ rows; the flag stays — #{failures.size} failure(s)" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    stream = failures.map { |message| check("failure", message) } + [state("demo#10", "ready", plan: "plans#1", title: "Base"), pause_event(true)]
    presenter, view, record = presenter_over(dir, parent: stream, child: nil)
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

  test "a record write whose readback disagrees is the footer's line, the flag as the stream says it: b on a flag the removal cannot take (dev#1278)" do
    Given "a paused driver whose flag is a directory: the removal leaves it"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, record = presenter_over(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base"), pause_event(true)], child: nil)
    record.paused_path.mkpath

    When
    presenter.on_key(Key::Build)
    presenter.on_tick(ended: false)

    Then "the refusal is the footer until the next key; the keys line still offers b, the flag standing"
    view.frames.fetch(1).footer == "the driver of plans#1 is still paused after the write"
    view.frames.fetch(2).footer == "the driver of plans#1 is still paused after the write"
    view.frames.fetch(2).keys == "↑↓ move · ⏎ details · ← → fold · h hold · b build · o open link · q detach"
    record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "l in the details of a leaf whose run is GitHub's — a dispatched driver's node — opens the run's page, the details staying: there is no local log to view (dev#1213)" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    run_url = "https://github.com/d3mlabs/demo/actions/runs/777"
    presenter, view, = presenter_over(dir, parent: [state("demo#10", "running", plan: "plans#1", title: "Base", run: run_url)], child: nil)

    When
    [Key::Enter, Key::Log].each { |key| presenter.on_key(key) }

    Then
    view.urls == [run_url]
    view.frames.fetch(0).rows.fetch(0).caption == "Base — #{run_url}"
    view.last_frame.screen == Screen::Details
    view.last_frame.facts.find { |fact| fact.label == "run" }.text == run_url

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a board over a finished build titles it finished, the tally its footer, and says nothing on q; a sub-plan whose driver has not started stays collapsed" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir, parent: parent_stream + [tally(built: ["demo#10"])], child: nil)

    When
    [Key::Down, Key::Down, Key::Right].each { |key| presenter.on_key(key) }
    outcome = presenter.on_key(Key::Quit)

    Then
    outcome == Outcome::Detached
    view.last_frame.title == "plans#1 · finished · 20261223T100000Z-0001"
    view.last_frame.footer == "tally — built: demo#10"
    view.last_frame.rows.map(&:ref) == ["demo#10", "demo#110", "plans#2", "demo#30", "demo#130"]
    view.last_frame.rows.fetch(2).caption == "Sub-plan — 0 of 3 — local:#{CHILD_ID}"
    view.last_frame.keys == "↑↓ move · ⏎ fold · ← → fold · h hold · o open link · q detach"
    presenter.parting_lines(outcome, width: 80) == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a board over a build whose driver died without a tally reads abandoned, and says so where the tally would be" do
    Given "a record whose driver's pid is one that has exited"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, = presenter_over(dir, child: nil, pid: gone_pid)

    When
    outcome = presenter.on_key(Key::Quit)

    Then "nothing to stop: q detaches, saying how to come back"
    outcome == Outcome::Detached
    view.last_frame.title == "plans#1 · abandoned · 20261223T100000Z-0001"
    view.last_frame.footer == "abandoned — the driver died without a tally"
    presenter.parting_lines(outcome, width: 80) ==
      ["{{i}} detached — the driver keeps building; `dev plan watch #{PLANS}#1` re-attaches, `dev plan watch` lists this machine's builds."]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a tick told the driver ended answers Ended, the frame shown; a tick that is not answers nothing" do
    Given
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, view, record = presenter_over(dir, child: nil)
    presenter.on_event(tally(built: ["demo#10"]), record: record)

    When
    going_on = presenter.on_tick(ended: false)
    ended = presenter.on_tick(ended: true)

    Then
    going_on.nil?
    ended == Outcome::Ended
    view.frames.size == 3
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
    presenter, view, record = presenter_over(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base")], child: nil, issues: issues)

    When
    on_q = presenter.on_key(Key::Quit)
    stopping = presenter.stopping?
    after_q = [Key::Hold, Key::Build, Key::Hold].map { |key| presenter.on_key(key) }
    sleep(0.02) while record.alive?
    record.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{PLANS}#1", states: { ref("demo#10") => Dev::Plan::State::Built }))
    presenter.on_event(record.events_after(0).fetch(0).fetch(-1), record: record)
    outcome = presenter.on_tick(ended: !record.alive?)

    Then "the frame after q says so on the footer; nothing pressed after q reached the store or the flag; the tally is the one line"
    on_q.nil?
    stopping
    after_q == [nil, nil, nil]
    outcome == Outcome::Stopped
    view.frames.fetch(1).footer == "stopping the driver — nothing in flight; its tally follows"
    view.last_frame.title == "plans#1 · finished · 20261223T100000Z-0001"
    issues.writes == []
    !record.paused?
    presenter.parting_lines(outcome, width: 80) == ["tally — built: demo#10"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "q with nothing in flight over a driver that dies without a tally ends the sitting as stopped, naming the log" do
    Given "a stand-in driver the interrupt ends without a word"
    dir = Dir.mktmpdir("dev-plan-board-")
    presenter, _view, record = presenter_over(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base")], child: nil)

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
    presenter, _view, record = presenter_over(dir, parent: [state("demo#10", "ready", plan: "plans#1", title: "Base")], child: nil)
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
    Given "demo#10's row in the state named, the tally after it when the build is over, the driver alive or gone"
    dir = Dir.mktmpdir("dev-plan-board-")
    stream = [state("demo#10", row_state, plan: "plans#1", title: "Base"), (tally(built: ["demo#10"]) if over)].compact
    presenter, _view, record = presenter_over(dir, parent: stream, child: nil, pid: alive ? stand_in_driver : gone_pid)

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
    label                          | row_state | over  | alive | said
    "a pass is in flight"          | "running" | false | true  | true
    "a pass is queued"             | "queued"  | false | true  | true
    "the build is over"            | "built"   | true  | true  | false
    "the driver is already gone"   | "ready"   | false | false | true
  end
end
