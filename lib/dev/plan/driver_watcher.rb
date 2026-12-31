# typed: strict
# frozen_string_literal: true

require "pathname"
require "stringio"
require_relative "../ui"
require_relative "board_acts"
require_relative "board_presenter"
require_relative "board_session"
require_relative "build_event"
require_relative "build_record"
require_relative "build_records"
require_relative "driver_process"
require_relative "screen"
require_relative "terminal_board_view"

module Dev
  module Plan
    # What `build --local` is once the driver is a process of its own
    # (dev#1161): a watcher over the driver's record. On a terminal it
    # waits for the driver's first derivation — the check findings come
    # before it, and a driver that ends on one ends before any board —
    # then sits at the board over the record, as `dev plan watch` does,
    # leaving when the driver ends (the tally printed) or on `q` (with a
    # pass in flight the driver builds on and the board said how to come
    # back; with none the sitting stopped it, dev#1227). Off a terminal
    # it tails `driver.log` to its stdout until the driver ends, so the
    # output is the log byte for byte; under `--json`, the record's
    # stream to stdout and the log to stderr. Either way Ctrl-C at the
    # watcher is forwarded to the driver's group, whose stop path ends
    # the passes and writes the tally the watcher then prints.
    class DriverWatcher
      extend T::Sig

      # How often the watcher looks at the record, the log and the driver, in seconds.
      POLL_INTERVAL = 0.1
      # Holding still for seconds between looks.
      Sleeper = T.type_alias { T.proc.params(seconds: Numeric).void }
      # The process's own sleep; a test hands its own.
      DEFAULT_SLEEPER = T.let(->(seconds) { Kernel.sleep(seconds) }, Sleeper)
      # The event kind before the first derivation: the board opens on
      # the first event of another kind.
      CHECK_EVENT = "check"
      # What the interrupt goes back to once the watcher is done, when
      # nothing had trapped it before.
      DEFAULT_HANDLER = "DEFAULT"

      # What a watcher prints of a file: the bytes it gained since the
      # last look, copied as they are.
      class Tail
        extend T::Sig

        sig { params(path: Pathname).void }
        def initialize(path)
          @path = path
          @offset = T.let(0, Integer)
        end

        # @param to [IO, StringIO] where the new bytes go
        # @return [void]
        sig { params(to: T.any(IO, StringIO)).void }
        def drain(to)
          return unless @path.file?

          bytes = @path.open("rb") do |file|
            file.seek(@offset)
            file.read
          end
          return if bytes.empty?

          @offset += bytes.bytesize
          to.write(bytes.force_encoding(Encoding::UTF_8))
        end
      end

      # @param driver [DriverProcess] the driver started for this watcher
      # @param records [BuildRecords] where the driver's record lands
      # @param id [String] the driver's dispatch id: its record's name
      # @param acts [BoardActs] what the board's keys act through (dev#1226)
      # @param ui [Dev::Ui] where the tally and the detach line go, on a terminal
      # @param out [IO, StringIO] the watcher's stdout: the log off a terminal, the stream under `json`
      # @param err [IO, StringIO] where the log goes under `json`
      # @param screen [Screen, nil] the terminal a board draws on; nil off one, under `json`, under `--dry`
      # @param json [Boolean] tail the stream, never a board
      # @param poll_interval [Float] seconds between looks
      # @param sleeper [Proc] how the watcher holds still between looks; the process's sleep by default
      # @param drivers [Class] what the board's `q` stops the driver through, by its pid
      sig do
        params(
          driver: DriverProcess, records: BuildRecords, id: String, acts: BoardActs, ui: Dev::Ui, out: T.any(IO, StringIO),
          err: T.any(IO, StringIO), screen: T.nilable(Screen), json: T::Boolean, poll_interval: Float, sleeper: Sleeper,
          drivers: BoardPresenter::Drivers,
        ).void
      end
      def initialize(driver:, records:, id:, acts:, ui:, out:, err:, screen:, json:, poll_interval: POLL_INTERVAL, sleeper: DEFAULT_SLEEPER,
        drivers: DriverProcess)
        @driver = driver
        @records = records
        @id = id
        @acts = acts
        @ui = ui
        @out = out
        @err = err
        @screen = screen
        @json = json
        @poll_interval = poll_interval
        @sleeper = sleeper
        @drivers = drivers
      end

      # Follow the driver to its end, or to `q`. Ctrl-C meanwhile is the
      # driver's: forwarded to its group, and the watcher goes on to the
      # tally the stop writes.
      #
      # @return [Process::Status, nil] how the driver ended; nil when the
      #   watcher left it building
      sig { returns(T.nilable(Process::Status)) }
      def run
        previous = Signal.trap(DriverProcess::STOP_SIGNAL) { @driver.interrupt }
        if @json
          tail_stream
        elsif @screen
          at_the_board(@screen)
        else
          tail_log
        end
      ensure
        Signal.trap(DriverProcess::STOP_SIGNAL, previous || DEFAULT_HANDLER)
      end

      private

      # Off a terminal: the driver's log, as it writes it.
      #
      # @return [Process::Status]
      sig { returns(Process::Status) }
      def tail_log
        log = Tail.new(@driver.log_path)
        until @driver.exited?
          log.drain(@out)
          @sleeper.call(@poll_interval)
        end
        log.drain(@out)
        @driver.wait
      end

      # Under `--json`: the stream on `out`, the log on `err`.
      #
      # @return [Process::Status]
      sig { returns(Process::Status) }
      def tail_stream
        stream = Tail.new(@records.dir(@id) / BuildRecord::STREAM_FILE)
        log = Tail.new(@driver.log_path)
        until @driver.exited?
          stream.drain(@out)
          log.drain(@err)
          @sleeper.call(@poll_interval)
        end
        stream.drain(@out)
        log.drain(@err)
        @driver.wait
      end

      # On a terminal: the board once the driver derives, until it ends or
      # `q`. A driver that ends before — a check failure, a refusal —
      # never had a board: its log is printed, as off a terminal. A `q`
      # that stopped the driver (nothing in flight; dev#1227) had the
      # sitting print the tally: the driver's exit is all that is left.
      #
      # @param screen [Screen]
      # @return [Process::Status, nil] nil on a `q` that detached
      sig { params(screen: Screen).returns(T.nilable(Process::Status)) }
      def at_the_board(screen)
        record = await_derivation
        if record.nil?
          Tail.new(@driver.log_path).drain(@out)
          return @driver.wait
        end

        view = TerminalBoardView.new(screen: screen)
        presenter = BoardPresenter.new(view: view, record: record, acts: @acts, records: @records, drivers: @drivers)
        session = BoardSession.new(
          presenter: presenter, view: view, records: @records, record: record, ui: @ui, ended: -> { @driver.exited? }, poll_interval: @poll_interval,
        )
        outcome = session.run
        return nil if outcome == BoardPresenter::Outcome::Detached

        say_tally(record) if outcome == BoardPresenter::Outcome::Ended
        @driver.wait
      end

      # Wait for the driver's record and its first event past the check
      # findings, or for the driver to end first. The record is whole
      # the moment it exists (the driver lands its facts by a rename), so
      # a `driver.json` that cannot be read is a broken record, not a
      # driver mid-write, and raises as one.
      #
      # @return [BuildRecord, nil] the record, deriving; nil when the driver ended before
      # @raise [BuildRecord::MissingDriverError] a `driver.json` of another shape
      sig { returns(T.nilable(BuildRecord)) }
      def await_derivation
        offset = 0
        record = T.let(nil, T.nilable(BuildRecord))
        loop do
          record ||= @records.record(@id)
          if record
            events, offset = record.events_after(offset)
            return record if events.any? { |event| event.fetch("event") != CHECK_EVENT }
          end
          return nil if @driver.exited?

          @sleeper.call(@poll_interval)
        end
      end

      # The driver's last word, on the terminal the board gave back.
      #
      # @param record [BuildRecord]
      # @return [void]
      sig { params(record: BuildRecord).void }
      def say_tally(record)
        tally = record.tally
        return if tally.nil?

        from = record.driver.ref.owner_repo
        BuildEvent::Tally.from_h(tally).row(from: from).lines(@ui.width).each { |line| @ui.note(line) }
      end
    end
  end
end
