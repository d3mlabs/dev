# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "rbconfig"
require "tmpdir"
require "stringio"
require "test_helper"
require "dev/plan"
require "support/fake_plan_issues"
require "support/fake_plan_store"
require "support/fake_screen"
require "support/recording_ui"

# A driver that is gone on its nth look, no process behind it: what the
# watcher's pacing is tested against.
class EndingDriver < Dev::Plan::DriverProcess
  include ExitStatuses

  # @param log_path [Pathname] the log the watcher tails
  # @param looks [Integer] the `exited?` that first answers true
  def initialize(log_path:, looks:)
    super(pid: 0, log_path: log_path)
    @looks = looks
    @looked = 0
  end

  def exited?
    @looked += 1
    @looked >= @looks
  end

  def wait
    exit_status(0)
  end
end

# The watcher's pacing, on the sleeper it is given; and the watcher and
# the driver as two processes (dev#1161): what reaches the driver when
# the watcher is killed or signalled. The watcher there is
# test/support/watch_fake_driver.rb — `DriverProcess.spawn` and
# `DriverWatcher` over the fake driver, off a terminal — started here as
# a child; the driver is the watcher's child in a group of its own, and
# outlives it. What the watcher does on a terminal, and how `build
# --local` composes the two, is the accessor's test.
transform!(RSpock::AST::Transformation)
class Dev::Plan::DriverWatcherTest < Minitest::Test
  include SorbetHelper

  REPO = "d3mlabs/demo"
  WATCHER = File.expand_path("../../support/watch_fake_driver.rb", __dir__)
  # How long a test waits for a process to do its part, in seconds.
  PATIENCE = 20

  def ref(number)
    Dev::Plan::IssueRef.new(owner_repo: REPO, number: number)
  end

  test "between looks at the driver the watcher holds still for its poll interval, on the sleeper it was given — #{where}" do
    Given "a driver gone on its third look, with a log and no record, and a watcher over it every quarter second"
    dir = Dir.mktmpdir("dev-plan-watcher-")
    (Pathname(dir) / "driver.log").write("building\n")
    driver = EndingDriver.new(log_path: Pathname(dir) / "driver.log", looks: 3)
    sleeper = typed_mock(Proc)
    streams = { out: StringIO.new, err: StringIO.new }
    watcher = Dev::Plan::DriverWatcher.new(
      driver: driver, records: Dev::Plan::BuildRecords.new(root: Pathname(dir) / "plan-builds"), id: "20261224T100000Z-0009",
      acts: Dev::Plan::BoardActs.new(issues: FakePlanIssues.new, store: FakePlanStore.new), ui: RecordingUi.new, out: streams.fetch(:out), err: streams.fetch(:err), screen: screen, json: json,
      poll_interval: 0.25, sleeper: sleeper,
    )

    When
    status = watcher.run

    Then "two waits of the interval: one after each look that found the driver building; the log reached its stream"
    2 * sleeper.call(0.25)
    status.success?
    streams.fetch(log_on).string == "building\n"

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    where             | screen         | json  | log_on
    "off a terminal"  | nil            | false | :out
    "under --json"    | nil            | true  | :err
    "on a terminal"   | FakeScreen.new | false | :out
  end

  # A scenario for the fake driver: a record of a check finding, two
  # states and a tally, the tally a stop writes beside it; `hold` keeps
  # the driver building after its events until stopped.
  def scenario(dir, hold:, pause: 0.2)
    scenario = Pathname(dir) / "scenario"
    facts = Dev::Plan::BuildRecord::Driver.new(
      ref: ref(1), pid: 0, command: "dev plan build #{REPO}#1 --local", started_at: Time.utc(2026, 12, 24, 10), checkout: Pathname(dir),
    )
    record = Dev::Plan::BuildRecord.create(dir: scenario / "record", driver: facts)
    record.stream_path.open("a") do |stream|
      ["check", "state", "state"].each do |event|
        stream.puts(JSON.generate("schema" => "dev-plan-build/1", "event" => event, "ref" => "#{REPO}#10", "state" => "running"))
      end
    end
    record.append(Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: { ref(10) => Dev::Plan::State::Built }))
    stopped = Dev::Plan::BuildEvent::Tally.new(plan: "#{REPO}#1", states: { ref(10) => Dev::Plan::State::Running }, stopped: [ref(10)])
    (scenario / "stopped.ndjson").write(stopped.json)
    (scenario / "pause").write(pause.to_s)
    FileUtils.touch(scenario / "hold") if hold
    scenario
  end

  # Start the watcher as a child, its output to `<dir>/watcher.log`, and
  # wait until the driver's record has its first event: the driver is
  # building, and the watcher — whose trap is set the moment the spawn
  # returns, long before a Ruby boots and writes a file — is past it.
  #
  # @return [Array(Integer, BuildRecord, Pathname)] the watcher's pid, the driver's record, the watcher's log
  def start_watcher(dir, scenario, id:)
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir) / "plan-builds")
    env = { "BUNDLE_GEMFILE" => File.join(DEV_ROOT, "Gemfile"), Dev::Plan::ChildDev::SHADOWENV_RECORD_ENV => nil }
    log = Pathname(dir) / "watcher.log"
    pid = Process.spawn(env, RbConfig.ruby, WATCHER, scenario.to_s, records.root.to_s, id, [:out, :err] => log.to_s, chdir: DEV_ROOT)
    record = wait_for do
      opened = records.record(id)
      opened if opened && opened.events.any?
    end
    [pid, record, log]
  end

  # @return [Object] the block's first truthy answer, within PATIENCE
  def wait_for
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + PATIENCE
    loop do
      value = yield
      return value if value
      raise "nothing within #{PATIENCE}s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep(0.05)
    end
  end

  # End a driver a test left building and wait for it to be gone: it is
  # init's child once its watcher died, so there is nothing to reap.
  def end_driver(record)
    Process.kill("KILL", record.driver.pid)
    wait_for { !record.alive? }
  rescue Errno::ESRCH
    nil
  end

  test "the watcher killed outright leaves the driver building: it finishes and writes its tally with nobody watching" do
    Given "a watcher over a driver that takes a while"
    dir = Dir.mktmpdir("dev-plan-watcher-")
    watcher, record, _log = start_watcher(dir, scenario(dir, hold: false), id: "20261224T100000Z-0001")

    When "the watcher is killed"
    Process.kill("KILL", watcher)
    _pid, status = Process.wait2(watcher)
    alive_after = record.alive?
    tally = wait_for { record.tally }
    wait_for { !record.alive? }

    Then
    status.termsig == Signal.list.fetch("KILL")
    alive_after
    tally.fetch("built") == ["#{REPO}#10"]
    record.status == Dev::Plan::BuildRecord::Status::Finished

    Cleanup
    end_driver(record)
    FileUtils.rm_rf(dir)
  end

  test "SIGHUP to the watcher — the terminal closing — ends the watcher and never reaches the driver" do
    Given "a watcher over a driver that holds until stopped"
    dir = Dir.mktmpdir("dev-plan-watcher-")
    watcher, record, _log = start_watcher(dir, scenario(dir, hold: true), id: "20261224T100000Z-0002")

    When
    Process.kill("HUP", watcher)
    _pid, status = Process.wait2(watcher)
    sleep(0.5)

    Then "the watcher died of the hangup; the driver is alive, still without a tally"
    status.termsig == Signal.list.fetch("HUP")
    record.alive?
    record.status == Dev::Plan::BuildRecord::Status::Running

    Cleanup
    end_driver(record)
    FileUtils.rm_rf(dir)
  end

  test "SIGINT to the watcher is forwarded to the driver's group: the driver writes the tally with the pass in flight stopped and ends, the watcher ends after it with its status" do
    Given "a watcher over a driver that holds until stopped"
    dir = Dir.mktmpdir("dev-plan-watcher-")
    watcher, record, log = start_watcher(dir, scenario(dir, hold: true), id: "20261224T100000Z-0003")

    When
    Process.kill("INT", watcher)
    _pid, status = Process.wait2(watcher)

    Then "the watcher exited 0 after the tally; its stdout is the driver's log to the end; the driver is gone"
    status.success?
    record.tally.fetch("stopped") == ["#{REPO}#10"]
    record.status == Dev::Plan::BuildRecord::Status::Finished
    log.read == record.driver_log_path.read
    log.read.end_with?("stopped\n")
    !record.alive?

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
