# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/board_stream_fixtures"
require "support/fake_board_view"
require "support/fake_label_store"
require "support/fake_plan_store"
require "support/pulled_plan_files"
require "support/recording_ui"

# The board's host (dev#1155, plans#135): a sitting over real record
# files, the streams tailed into the presenter as they grow — a sub-plan
# driver's found by its dispatch id — a key per tick from the view, the
# presenter's outcome returned and its parting word on the Ui. The
# presenter's rules are its own test's; here the frames are read for
# what the tailing put in them.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BoardSessionTest < Minitest::Test
  include BoardStreamFixtures
  include PulledPlanFiles

  Key = Dev::Plan::Key
  Outcome = Dev::Plan::BoardPresenter::Outcome

  def session_over(records, record, view, ui: RecordingUi.new, issues: FakeLabelStore.new, ended: Dev::Plan::BoardSession::NEVER_ENDED)
    presenter = Dev::Plan::BoardPresenter.new(view: view, record: record, acts: Dev::Plan::BoardActs.new(issues: issues, store: FakePlanStore.new), records: records)
    Dev::Plan::BoardSession.new(presenter: presenter, view: view, records: records, record: record, ui: ui, ended: ended, poll_interval: 0.01)
  end

  test "a sitting tails the parent's stream and the sub-plan driver's by dispatch id — both in the first frame — follows a stream as it grows, opens the sub-plan node's log from its own record, and q detaches naming `dev plan watch`" do
    Given "the two records; a third pass of the child's written while the board is up"
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir)
    ui = RecordingUi.new
    grows = lambda do |_view|
      records.record(CHILD_ID).stream_path.open("a") { |stream| stream.write("#{JSON.generate(state("demo#22", "built", plan: "plans#2", title: "Second of sub", pull_request: pull_request(122, title: "Second: the PR")))}\n") }
      nil
    end
    view = FakeBoardView.new(keys: [Key::Down, Key::Down, Key::Right, Key::Down, Key::Down, Key::Down, Key::Enter, Key::Log, grows, Key::Escape, Key::Escape, Key::Quit], size: [12, 120])

    When
    outcome = session_over(records, record, view, ui: ui).run

    Then "a frame per tick and per key: the first has both streams whole; the tick after the child's write shows its new state; the view entered once and given back"
    outcome == Outcome::Detached
    view.opened == 1
    !view.open?
    view.frames.size == 23
    view.frames.fetch(0).rows.map(&:ref) == ["demo#10", "demo#110", "plans#2", "demo#30", "demo#130"]
    view.frames.fetch(0).rows.fetch(2).caption == "Sub-plan — 1 of 2 — local:#{CHILD_ID}"
    view.frames.fetch(5).rows.map(&:ref) == ["demo#10", "demo#110", "plans#2", "demo#21", "demo#121", "demo#22", "demo#30", "demo#130"]
    view.frames.fetch(13).title == "demo#22  Second of sub"
    view.frames.fetch(15).title == "demo#22  Second of sub — #{Pathname(dir) / "builds" / CHILD_ID / "22.log"}"
    view.frames.fetch(15).text == "second pass begins\nstill going\n"
    view.last_frame.rows.map(&:ref) == ["demo#10", "demo#110", "plans#2", "demo#21", "demo#121", "demo#22", "demo#122", "demo#30", "demo#130"]
    view.last_frame.rows.fetch(2).caption == "Sub-plan — 2 of 2 — local:#{CHILD_ID}"
    ui.rows == [[:note, "{{i}} detached — the driver keeps building; `dev plan watch #{PLANS}#1` re-attaches, `dev plan watch` lists this machine's builds.", 0]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a sub-plan's record that appears after the dispatch is followed from the tick it exists; one that never appears leaves the row collapsed on the store's count" do
    Given "the parent's stream naming the dispatch, no child record yet; the child's record created while the board is up"
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, child: nil)
    appears = lambda do |_view|
      sub = records.create(id: CHILD_ID, driver: Dev::Plan::BuildRecord::Driver.new(
        ref: ref("plans#2"), pid: Process.pid, command: "dev plan build #{PLANS}#2 --local", started_at: Time.now, checkout: Pathname(dir),
      ))
      child_stream.each { |event| sub.stream_path.open("a") { |stream| stream.write("#{JSON.generate(event)}\n") } }
      nil
    end
    view = FakeBoardView.new(keys: [Key::Down, Key::Down, Key::Right, appears, Key::Quit], size: [12, 120])

    When
    session_over(records, record, view).run

    Then "the frame → drew, before the record existed; the tick after it does, the sub-plan's rows under it"
    view.frames.fetch(5).rows.map(&:ref) == ["demo#10", "demo#110", "plans#2", "demo#30", "demo#130"]
    view.frames.fetch(5).rows.fetch(2).caption == "Sub-plan — 0 of 3 — local:#{CHILD_ID}"
    view.frames.fetch(5).rows.fetch(2).fold == Dev::Plan::Frame::Fold::Collapsed
    view.last_frame.rows.map(&:ref) == ["demo#10", "demo#110", "plans#2", "demo#21", "demo#121", "demo#22", "demo#30", "demo#130"]
    view.last_frame.rows.fetch(2).fold == Dev::Plan::Frame::Fold::Expanded

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The model is the pulled files (dev#1280): the host watches them and
  # has the presenter derive again when the driver's pass refreshed them.
  test "a sitting over a checkout with pulled files derives its rows from them on the first tick, and again on the tick after the driver's pass refreshes them; a tick they did not move draws no extra frame" do
    Given "the files the driver left under its checkout; a pass that refreshes them — demo#22 built since — while the board is up"
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, parent: [dispatch("plans#2", plan: "plans#1", id: CHILD_ID, sub_plan: true)], child: [])
    pull_files(dir, board_plan)
    refreshes = lambda do |_view|
      pull_files(dir, board_plan.add("demo#22", title: "Second of sub", parent: "plans#2", pull_request: demo_pull_request(122, title: "Second: the PR")))
      nil
    end
    view = FakeBoardView.new(keys: [Key::Down, Key::Down, Key::Down, Key::Right, refreshes, Key::Quit], size: [12, 120])

    When
    outcome = session_over(records, record, view).run

    Then "the snapshot's frame and the tick's on the first tick; the keys' frames; the refresh's snapshot and tick; the quit's"
    outcome == Outcome::Detached
    view.frames.size == 13
    view.frames.fetch(0).rows.map(&:ref) == %w[plans#1 demo#10 demo#110 plans#2 plans#3 demo#30 demo#130]
    view.frames.fetch(0).rows.fetch(3).caption == "Sub-plan — 1 of 2 — local:#{CHILD_ID}"
    view.frames.fetch(9).rows.map(&:ref) == %w[plans#1 demo#10 demo#110 plans#2 demo#21 demo#121 demo#22 plans#3 demo#30 demo#130]
    view.last_frame.rows.map(&:ref) == %w[plans#1 demo#10 demo#110 plans#2 demo#21 demo#121 demo#22 demo#122 plans#3 demo#30 demo#130]
    view.last_frame.rows.fetch(3).caption == "Sub-plan — 2 of 2 — local:#{CHILD_ID}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a sitting told the driver ended leaves on that tick, the tally ingested and no key pressed, saying nothing: how the watcher leaves the board to print it (dev#1161)" do
    Given "a stream whose tally lands on the third tick, and an `ended` that answers once it has"
    dir = Dir.mktmpdir("dev-plan-board-")
    records, record = records_of(dir, child: nil)
    ui = RecordingUi.new
    ticks = 0
    view = FakeBoardView.new(then: lambda { |_view|
      ticks += 1
      record.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{PLANS}#1", states: { ref("demo#10") => Dev::Plan::State::Built })) if ticks == 3
      nil
    })
    ended = -> { !record.tally.nil? }

    When
    outcome = session_over(records, record, view, ui: ui, ended: ended).run

    Then
    outcome == Outcome::Ended
    !view.open?
    view.last_frame.title == "finished · 20261223T100000Z-0001"
    view.last_frame.footer == "tally — built: demo#10"
    ui.rows == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "q with nothing in flight stops the driver: the interrupt sent, the keys waiting, the board held to the tally and the tally said on the terminal given back (dev#1227)" do
    Given "a driver standing in as the real one's stop path — the interrupt lands its tally on the stream and ends it — and keys after q that would write"
    dir = Dir.mktmpdir("dev-plan-board-")
    stream = Pathname(dir) / "builds" / PARENT_ID / Dev::Plan::BuildRecord::STREAM_FILE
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
    view = FakeBoardView.new(keys: [Key::Quit, Key::Hold, Key::Build, Key::Hold], size: [12, 120])

    When
    outcome = session_over(records, record, view, ui: ui, issues: issues).run

    Then "stopped; the frame after q says so on the footer; nothing pressed after q reached the store or the flag; the tally is the one line"
    outcome == Outcome::Stopped
    !view.open?
    view.frames.fetch(1).footer == "stopping the driver — nothing in flight; its tally follows"
    view.last_frame.title == "finished · 20261223T100000Z-0001"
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
    view = FakeBoardView.new(keys: [Key::Quit], size: [12, 120])

    When
    outcome = session_over(records, record, view, ui: ui).run

    Then
    outcome == Outcome::Stopped
    !record.alive?
    ui.rows == [[:note, "{{x}} the driver of #{PLANS}#1 ended without a tally — its log: #{record.driver_log_path}", 0]]

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
