# typed: strict
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "time"
require_relative "build_event"
require_relative "issue_ref"

module Dev
  module Plan
    # What one local driver leaves under the state dir (dev#1155): a
    # directory named by its dispatch id — the one it was dispatched
    # under for a sub-plan's driver, one it minted for a driver an
    # operator started — holding `driver.json` (the ref, the pid, the
    # command, when it started, the checkout), `stream.ndjson` (the
    # driver's own `--json` stream, every event, appended as emitted),
    # one `<node number>.log` per pass, the pass's combined output as the
    # executor's pipe delivered it, and `driver.log`, the driver's own
    # stdout and stderr — the log it would have printed on a terminal —
    # opened by the watcher that started it (dev#1161). The board renders
    # the stream and nothing else; `dev plan watch` lists and re-attaches
    # from these. A record may be deleted any time after its tally.
    class BuildRecord
      extend T::Sig

      # The directory carries no `driver.json`, or one that cannot be read
      # as a driver's facts: not a record.
      class MissingDriverError < RuntimeError; end

      DRIVER_FILE = "driver.json"
      STREAM_FILE = "stream.ndjson"
      DRIVER_LOG_FILE = "driver.log"
      LOG_SUFFIX = ".log"
      # How `started_at` is written: ISO 8601, UTC, to the second — what `Time.iso8601` reads back.
      TIME_FORMAT = "%Y-%m-%dT%H:%M:%SZ"
      # The event kind the record ends on when its driver ended.
      TALLY = "tally"

      # Where a record is in its life, read back from the files and the
      # process table.
      class Status < T::Enum
        enums do
          # The driver is alive and has not written its tally.
          Running = new("running")
          # The tally is written.
          Finished = new("finished")
          # No tally, and no such process: the driver died mid-build.
          Abandoned = new("abandoned")
        end
      end

      # The facts `driver.json` holds.
      class Driver < T::Struct
        extend T::Sig

        # The plan, sub-plan or leaf the driver builds.
        const :ref, IssueRef
        # The driver process.
        const :pid, Integer
        # The command the driver ran as, `dev plan build … --local …`.
        const :command, String
        const :started_at, Time
        # The checkout the driver ran in.
        const :checkout, Pathname

        # @return [Hash] JSON-ready
        sig { returns(T::Hash[String, T.untyped]) }
        def to_h
          {
            "ref" => ref.to_s, "pid" => pid, "command" => command,
            "started_at" => started_at.utc.strftime(TIME_FORMAT), "checkout" => checkout.to_s,
          }
        end

        class << self
          extend T::Sig

          # @param hash [Hash] as {#to_h} wrote it
          # @return [Driver]
          # @raise [KeyError, ArgumentError, IssueRef::MalformedError] on a hash of another shape
          sig { params(hash: T::Hash[String, T.untyped]).returns(Driver) }
          def from_h(hash)
            new(
              ref: IssueRef.parse(hash.fetch("ref"), default_repo: ""),
              pid: Integer(hash.fetch("pid")),
              command: hash.fetch("command").to_s,
              started_at: Time.iso8601(hash.fetch("started_at").to_s).utc,
              checkout: Pathname(hash.fetch("checkout")),
            )
          end
        end
      end

      class << self
        extend T::Sig

        # Write a new record: its directory, `driver.json`, an empty stream.
        # The facts land whole, by a rename: a watcher polling for the
        # record (`BuildRecords#record`) finds no `driver.json` or a whole
        # one, never the first bytes of it.
        #
        # @param dir [Pathname] the record's directory, named by the dispatch id
        # @param driver [Driver]
        # @return [BuildRecord]
        sig { params(dir: Pathname, driver: Driver).returns(BuildRecord) }
        def create(dir:, driver:)
          FileUtils.mkdir_p(dir)
          staged = dir / "#{DRIVER_FILE}.tmp"
          staged.write("#{JSON.pretty_generate(driver.to_h)}\n")
          File.rename(staged, dir / DRIVER_FILE)
          FileUtils.touch(dir / STREAM_FILE)
          new(dir: dir, driver: driver)
        end

        # Read a record another process wrote.
        #
        # @param dir [Pathname]
        # @return [BuildRecord]
        # @raise [MissingDriverError] no `driver.json`, or one of another shape
        sig { params(dir: Pathname).returns(BuildRecord) }
        def open(dir)
          path = dir / DRIVER_FILE
          raise MissingDriverError, "#{dir} is not a build record: no #{DRIVER_FILE}" unless path.file?

          new(dir: dir, driver: Driver.from_h(JSON.parse(path.read)))
        rescue JSON::ParserError, KeyError, ArgumentError, TypeError, IssueRef::MalformedError => e
          raise MissingDriverError, "#{path} cannot be read as a driver's facts: #{e.message}"
        end
      end

      sig { returns(Pathname) }
      attr_reader :dir

      sig { returns(Driver) }
      attr_reader :driver

      # @param dir [Pathname] the record's directory
      # @param driver [Driver] what its `driver.json` holds
      sig { params(dir: Pathname, driver: Driver).void }
      def initialize(dir:, driver:)
        @dir = dir
        @driver = driver
      end

      # @return [String] the dispatch id: the directory's name
      sig { returns(String) }
      def id
        @dir.basename.to_s
      end

      # @return [Pathname] the stream file
      sig { returns(Pathname) }
      def stream_path
        @dir / STREAM_FILE
      end

      # One event onto the stream, as the driver's `--json` would print it.
      #
      # @param event [BuildEvent]
      # @return [void]
      sig { params(event: BuildEvent).void }
      def append(event)
        File.open(stream_path, File::WRONLY | File::APPEND | File::CREAT, 0o644) { |stream| stream.write(event.json) }
      end

      # @param number [Integer] the node's number
      # @return [Pathname] `<dir>/<number>.log`, the pass's combined output
      sig { params(number: Integer).returns(Pathname) }
      def log_path(number)
        @dir / "#{number}#{LOG_SUFFIX}"
      end

      # @return [Pathname] `<dir>/driver.log`, the driver's own output
      sig { returns(Pathname) }
      def driver_log_path
        @dir / DRIVER_LOG_FILE
      end

      # Every event of the stream so far, as the JSON objects the driver
      # wrote. A line still being written (no newline yet) is left for
      # the next read.
      #
      # @return [Array<Hash>]
      sig { returns(T::Array[T::Hash[String, T.untyped]]) }
      def events
        events, _offset = events_after(0)
        events
      end

      # The events written past a byte offset — how a board tails a
      # stream: it keeps the offset answered and asks again.
      #
      # @param offset [Integer] where the last read ended
      # @return [Array(Array<Hash>, Integer)] the whole lines since, and where they end
      sig { params(offset: Integer).returns([T::Array[T::Hash[String, T.untyped]], Integer]) }
      def events_after(offset)
        return [[], offset] unless stream_path.file?

        # Binary, so the index of the last newline is a byte offset.
        text = stream_path.open("rb") do |stream|
          stream.seek(offset)
          stream.read
        end
        last_newline = text.rindex("\n")
        whole = last_newline ? T.must(text[0..last_newline]) : +""
        lines = whole.force_encoding(Encoding::UTF_8).split("\n").reject(&:empty?)
        [lines.map { |line| T.cast(JSON.parse(line), T::Hash[String, T.untyped]) }, offset + whole.bytesize]
      end

      # @return [Hash, nil] the tally event, once the driver wrote it
      sig { returns(T.nilable(T::Hash[String, T.untyped])) }
      def tally
        events.reverse.find { |event| event["event"] == TALLY }
      end

      # Whether the driver's process is still alive. A process of another
      # user answers "not yours", which is still alive.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def alive?
        Process.kill(0, @driver.pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      # @return [Status] finished once the tally is written; else running
      #   while the driver lives, abandoned when it does not
      sig { returns(Status) }
      def status
        return Status::Finished if tally
        return Status::Running if alive?

        Status::Abandoned
      end

      # @return [Time] when the stream last grew: the last event's time
      sig { returns(Time) }
      def last_event_at
        stream_path.file? ? stream_path.mtime : @driver.started_at
      end
    end
  end
end
