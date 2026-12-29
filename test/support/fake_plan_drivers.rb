# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "dev/plan/driver_process"
require "dev/plan/drivers"
require "support/captured_status"

# The `Dev::Plan::Drivers` role in this process (dev#1271): what a test
# of the verbs that start, watch and stop a driver stands where
# `DriverProcess` would start `dev plan build-driver` as a process of
# its own. Each driver it starts replays a scenario directory — the
# record a real driver over the fake executor wrote — under the id in
# its argv, the way `test/support/fake_plan_driver.rb` replays it as a
# child; but in this process, one event per look: every `exited?` the
# watcher asks advances the replay by one event, so a test at poll
# interval zero runs the whole replay as fast as the watcher reads it,
# and the order of what the watcher saw is the order of its looks.
#
#   scenario/record/driver.json    the facts, the pid replaced by this process's
#   scenario/record/stream.ndjson  the events, one appended per look; a last
#                                  `tally` line is held for the end
#   scenario/stopped.ndjson        the tally an interrupt appends instead, when
#                                  present; absent, the interrupt ends the
#                                  driver as a signal ends any
#   scenario/hold                  when present, after the events: stay
#                                  building until interrupted or `release`d
#   scenario/status                the exit status, 0 when absent
#
# `starts` keeps what each start was asked — the argv, the env, the
# record dir, the chdir — for a test to read back in place of the files
# the child fake leaves. The drivers' pid is this process's: the record
# reads as a running driver's while the fake builds, and a stop reaches
# it through `interrupt` by that pid, as `dev plan stop` and the board's
# `q` send it.
class FakePlanDrivers
  include Dev::Plan::Drivers

  # One start, as the accessor asked it.
  Start = Struct.new(:argv, :env, :dir, :chdir, keyword_init: true) do
    # @return [String] the dispatch id the driver was started under
    def id
      argv.fetch(argv.index("--record") + 1)
    end
  end

  # @return [Array<Start>] every start, in order
  attr_reader :starts

  # @return [Array<Driver>] every driver started, in order
  attr_reader :drivers

  # @param scenarios [Array<Pathname>] one scenario per start, in order;
  #   the last one serves every start past the end
  def initialize(*scenarios)
    @scenarios = scenarios
    @starts = []
    @drivers = []
  end

  def start(argv:, env:, dir:, chdir:)
    @starts << Start.new(argv: argv, env: env, dir: dir, chdir: chdir)
    scenario = @scenarios.fetch([@starts.size, @scenarios.size].min - 1)
    driver = Driver.new(scenario: scenario, dir: dir)
    @drivers << driver
    driver
  end

  def interrupt(pid)
    running = @drivers.select { |driver| driver.pid == pid && !driver.ended? }
    raise Errno::ESRCH, "no driver of pid #{pid}" if running.empty?

    running.each(&:interrupt)
  end

  # @return [Driver] the one driver started, or the last
  def driver
    @drivers.fetch(-1)
  end

  # A driver replaying a scenario in this process. A `DriverProcess` by
  # type — what the role answers — with nothing of the process: its pid
  # is this process's, and its end is the replay's.
  class Driver < Dev::Plan::DriverProcess
    # How many looks a `wait` on a holding driver is given before it is
    # called a test's mistake rather than a replay in progress.
    WAIT_LOOKS = 10_000

    # @param scenario [Pathname]
    # @param dir [Pathname] the record's directory, named by the dispatch id
    def initialize(scenario:, dir:)
      super(pid: Process.pid, log_path: dir / Dev::Plan::BuildRecord::DRIVER_LOG_FILE)
      @scenario = scenario
      @dir = dir
      @status = nil
      @released = false
      lines = scenario.join("record", "stream.ndjson").readlines
      @tally = lines.last && JSON.parse(lines.last).fetch("event") == "tally" ? lines.pop : nil
      @pending = lines
      land_record
    end

    # Whether the replay is over; never advances it.
    #
    # @return [Boolean]
    def ended?
      !@status.nil?
    end

    # One look: the next event lands, or the end does.
    #
    # @return [Process::Status, nil]
    def exit_status
      advance
      @status
    end

    # The replay to its end.
    #
    # @return [Process::Status]
    # @raise [RuntimeError] a holding driver nobody releases or interrupts
    def wait
      WAIT_LOOKS.times do
        advance
        return @status if @status
      end
      raise "FakePlanDrivers: waited #{WAIT_LOOKS} looks on a driver still holding — release or interrupt it"
    end

    # The stop: the stopped tally appended and the driver ended, as the
    # real one's SIGINT path does; ended by the signal without a tally
    # when the scenario has no stop path.
    #
    # @return [void]
    def interrupt
      return if ended?

      stopped = @scenario / "stopped.ndjson"
      if stopped.file?
        append(stopped.read)
        log("stopped")
        finish(0)
      else
        finish(:interrupted)
      end
    end

    # Let a holding driver end on its own, as `scenario/release` lets the child fake.
    #
    # @return [void]
    def release
      @released = true
    end

    private

    # @return [void]
    def advance
      return if ended?

      if (line = @pending.shift)
        append(line)
        log(JSON.parse(line).values_at("event", "ref", "state").compact.join(" "))
      elsif !holding?
        if @tally
          append(@tally)
          log("tally")
        end
        finish(@scenario.join("status").file? ? Integer(@scenario.join("status").read) : 0)
      end
    end

    # @return [Boolean] whether the scenario holds after its events, and nothing released it
    def holding?
      @scenario.join("hold").file? && !@released
    end

    # @param code [Integer, :interrupted]
    # @return [void]
    def finish(code)
      @status = CapturedStatus.of(code)
    end

    # The facts landed whole, as `BuildRecord.create` lands them.
    #
    # @return [void]
    def land_record
      FileUtils.mkdir_p(@dir)
      facts = JSON.parse(@scenario.join("record", "driver.json").read).merge("pid" => pid)
      (@dir / "driver.json.tmp").write("#{JSON.pretty_generate(facts)}\n")
      File.rename(@dir / "driver.json.tmp", @dir / "driver.json")
      FileUtils.touch(@dir / Dev::Plan::BuildRecord::STREAM_FILE)
      log("driver #{pid}: building #{facts.fetch("ref")}")
    end

    # @param line [String] one event, as the stream carries it
    # @return [void]
    def append(line)
      File.open(@dir / Dev::Plan::BuildRecord::STREAM_FILE, File::WRONLY | File::APPEND) { |file| file.write(line) }
    end

    # @param text [String] one line of the driver's log
    # @return [void]
    def log(text)
      File.open(log_path, File::WRONLY | File::CREAT | File::APPEND) { |file| file.write("#{text}\n") }
    end
  end
end
