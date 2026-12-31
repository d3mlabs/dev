# typed: strict
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "time"
require_relative "../cache_ttl"
require_relative "build_event"
require_relative "driver_identity"
require_relative "issue_ref"
require_relative "rework_rule"
require_relative "run"
require_relative "workspace"

module Dev
  module Plan
    # What one local driver leaves under the state dir (dev#1155): a
    # directory named by the dispatch id the watcher minted for it,
    # holding `driver.json` (the ref, the pid, the
    # command, when it started, the checkout), `stream.ndjson` (the
    # driver's own `--json` stream, every event, appended as emitted),
    # one `<node number>.log` per pass, the pass's combined output — the
    # file is the pass's stdout and stderr — one `<node number>.json` per pass —
    # the run record: how the pass stands and how it ended, the local
    # executor's fact any driver or board on the machine reads back
    # (dev#1179) — and `driver.log`, the driver's own stdout and stderr
    # — the log it would have printed on a terminal — opened by the
    # watcher that started it (dev#1161). The board renders the stream
    # and nothing else; `dev plan watch` lists and re-attaches from
    # these. The record also carries the driver's one piece of execution
    # state another process may set (dev#1225): `paused`, a file present
    # or absent, which the orchestrator reads before it starts anything
    # on every pass — pause is this driver's, local and ephemeral, where
    # a hold is the node's mark on GitHub — and `wake` (dev#1281), an
    # empty file whose mtime is the one fact: touched by an act at a
    # board, read by the waiting driver, which passes again at once when
    # it moved. Nothing is ever written into it. A record may be deleted
    # any time after its tally; a driver that starts removes the finished
    # and abandoned ones whose newest file is older than the cache TTL
    # (dev#1196).
    class BuildRecord
      extend T::Sig

      # The directory carries no `driver.json`, or one that cannot be read
      # as a driver's facts: not a record.
      class MissingDriverError < RuntimeError; end

      # A `<node number>.json` that cannot be read as a run record: not
      # this dev's schema, or a field missing or malformed.
      class MalformedRunError < RuntimeError; end

      DRIVER_FILE = "driver.json"
      STREAM_FILE = "stream.ndjson"
      DRIVER_LOG_FILE = "driver.log"
      # The flag: present, the driver dispatches nothing; absent, it drives.
      PAUSED_FILE = "paused"
      # The wake: its mtime moves when an act wants the driver's next pass now.
      WAKE_FILE = "wake"
      # The rework requests (dev#1334): one empty file per node number
      # under it, present while a rework of the node is asked and not
      # yet dispatched.
      REWORK_DIR = "rework"
      LOG_SUFFIX = ".log"
      RUN_SUFFIX = ".json"
      # What names a run record among the directory's files: the node's
      # number and the suffix — `driver.json` is not one.
      RUN_FILE = /\A\d+#{Regexp.escape(RUN_SUFFIX)}\z/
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
        # Whether a watcher with a screen started the driver — one whose
        # `q` ends it, so the driver idles at a lull instead of ending
        # (dev#1232); a watcher that re-attaches reads which it is here.
        const :attended, T::Boolean, default: false
        # Whether the build is a `--reach` one — the selection that
        # follows blockers into other plans — so a board over the record
        # lists the members the driver does (dev#1280).
        const :reach, T::Boolean, default: false
        # Whether the driver runs its passes on this machine (`--local`)
        # rather than dispatching them to the pools. A rework request
        # (dev#1334) is either's: the local driver runs the pass here,
        # the dispatched one sends it to the pools (dev#1339).
        const :local, T::Boolean, default: false
        # The rule the driver derives `rework` by (dev#1338) — the
        # checkout's `plan: rework:` cap and the driver's identity — so a
        # board over the record derives the verdict the driver does; nil
        # for a driver without one (a dispatched driver's record).
        const :rework, T.nilable(ReworkRule), default: nil
        # The identity the driver drives as (plans#139, *driving is
        # claiming*; dev#1296) — what the board's `b` claims an unowned
        # plan for, through the same act `dev plan build` claims by; nil
        # for a record from before the identity was kept, whose `b` can
        # claim nothing.
        const :identity, T.nilable(DriverIdentity), default: nil

        # @return [Pathname] where the driver pulls and refreshes the
        #   reach's plan files (plans#137): the checkout's `.cursor/plans/`
        sig { returns(Pathname) }
        def plans_dir
          Workspace.plans_dir_of(checkout)
        end

        # @return [Hash] JSON-ready
        sig { returns(T::Hash[String, T.untyped]) }
        def to_h
          {
            "ref" => ref.to_s, "pid" => pid, "command" => command,
            "started_at" => started_at.utc.strftime(TIME_FORMAT), "checkout" => checkout.to_s, "attended" => attended, "reach" => reach,
            "local" => local, "rework" => rework&.to_h, "identity" => identity&.login,
          }
        end

        class << self
          extend T::Sig

          # @param hash [Hash] as {#to_h} wrote it
          # @return [Driver]
          # @raise [KeyError, ArgumentError, IssueRef::MalformedError] on a hash of another shape
          # @raise [DriverIdentity::NotAssignableError] an `identity` that is a bot's login
          sig { params(hash: T::Hash[String, T.untyped]).returns(Driver) }
          def from_h(hash)
            new(
              ref: IssueRef.parse(hash.fetch("ref"), default_repo: ""),
              pid: Integer(hash.fetch("pid")),
              command: hash.fetch("command").to_s,
              started_at: Time.iso8601(hash.fetch("started_at").to_s).utc,
              checkout: Pathname(hash.fetch("checkout")),
              # A record from before dev#1232 carries no `attended`; its driver was not.
              attended: hash.fetch("attended", false) == true,
              # A record from before dev#1280 carries no `reach`; its board lists the subtree.
              reach: hash.fetch("reach", false) == true,
              # A record from before dev#1334 carries no `local`; its command spells the flag.
              local: hash.fetch("local") { hash.fetch("command").to_s.split.include?("--local") } == true,
              # A record from before dev#1338 carries no `rework`; its driver derived none.
              rework: hash["rework"].nil? ? nil : ReworkRule.from_h(hash.fetch("rework")),
              # A record from before dev#1296 carries no `identity`; its board's `b` claims nothing.
              identity: hash["identity"].nil? ? nil : DriverIdentity.new(login: hash.fetch("identity").to_s),
            )
          end
        end
      end

      # What `<node number>.json` holds (dev#1179): one leaf's pass the
      # local executor dispatched, as it stands — never a sub-plan's,
      # which is derived and never run (plans#139). Written by the driver
      # that dispatched it, at dispatch and at every change after (the
      # child started, the child ended), so a reader in another process
      # — another driver, a restarted one, a board — derives the node
      # from the same facts the driver's memory holds. Schema
      # `dev-plan-run/1`.
      class RunRecord < T::Struct
        extend T::Sig

        SCHEMA = "dev-plan-run/1"

        # The node the pass built.
        const :ref, IssueRef
        # The dispatch id the pass ran under — the run's `local:<id>` URL.
        const :dispatch_id, String
        const :status, Run::Status
        # How the pass ended; nil until it has.
        const :outcome, T.nilable(Run::Outcome)
        # The child's exit status; nil until it ended, or when a signal ended it.
        const :exit_status, T.nilable(Integer)
        # The child's pid; nil while queued under a cap.
        const :pid, T.nilable(Integer)
        const :dispatched_at, Time
        const :ended_at, T.nilable(Time)
        # The worktree the pass kept, read back once it ended; nil for one that left none.
        const :worktree, T.nilable(Pathname)
        # The pass's log beside this file; nil while queued under a cap.
        const :log, T.nilable(Pathname)

        # @return [Boolean] whether the pass has ended
        sig { returns(T::Boolean) }
        def completed?
          status == Run::Status::Completed
        end

        # @return [Run] the run as the executor answers it from memory
        sig { returns(Run) }
        def run
          Run.new(status: status, outcome: outcome, url: "#{Run::LOCAL_SCHEME}#{dispatch_id}", worktree: worktree, log: log, exit_status: exit_status)
        end

        # @return [Hash] JSON-ready
        sig { returns(T::Hash[String, T.untyped]) }
        def to_h
          {
            "schema" => SCHEMA, "ref" => ref.to_s, "dispatch_id" => dispatch_id, "status" => status.serialize,
            "outcome" => outcome&.serialize, "exit_status" => exit_status, "pid" => pid,
            "dispatched_at" => dispatched_at.utc.strftime(TIME_FORMAT), "ended_at" => ended_at&.utc&.strftime(TIME_FORMAT),
            "worktree" => worktree&.to_s, "log" => log&.to_s,
          }
        end

        class << self
          extend T::Sig

          # @param hash [Hash] as {#to_h} wrote it
          # @return [RunRecord]
          # @raise [KeyError, ArgumentError, IssueRef::MalformedError] on a hash of another shape or schema
          sig { params(hash: T::Hash[String, T.untyped]).returns(RunRecord) }
          def from_h(hash)
            schema = hash.fetch("schema")
            raise ArgumentError, "schema #{schema.inspect} is not #{SCHEMA}" unless schema == SCHEMA

            outcome = hash.fetch("outcome")
            new(
              ref: IssueRef.parse(hash.fetch("ref"), default_repo: ""),
              dispatch_id: hash.fetch("dispatch_id").to_s,
              status: Run::Status.deserialize(hash.fetch("status")),
              outcome: outcome.nil? ? nil : Run::Outcome.deserialize(outcome),
              exit_status: hash.fetch("exit_status")&.then { |value| Integer(value) },
              pid: hash.fetch("pid")&.then { |value| Integer(value) },
              dispatched_at: Time.iso8601(hash.fetch("dispatched_at").to_s).utc,
              ended_at: hash.fetch("ended_at")&.then { |value| Time.iso8601(value.to_s).utc },
              worktree: hash.fetch("worktree")&.then { |value| Pathname(value) },
              log: hash.fetch("log")&.then { |value| Pathname(value) },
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
          write_whole(dir / DRIVER_FILE, driver.to_h)
          FileUtils.touch(dir / STREAM_FILE)
          new(dir: dir, driver: driver)
        end

        # A JSON file landed whole: written beside its place and renamed
        # into it, so a reader in another process finds the file absent
        # or complete, never its first bytes.
        #
        # @param path [Pathname] where the file goes
        # @param hash [Hash] what it holds, JSON-ready
        # @return [void]
        sig { params(path: Pathname, hash: T::Hash[String, T.untyped]).void }
        def write_whole(path, hash)
          staged = path.sub_ext("#{path.extname}.tmp")
          staged.write("#{JSON.pretty_generate(hash)}\n")
          File.rename(staged, path)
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

      # @param number [Integer] the node's number
      # @return [Pathname] `<dir>/<number>.json`, the pass's run record
      sig { params(number: Integer).returns(Pathname) }
      def run_path(number)
        @dir / "#{number}#{RUN_SUFFIX}"
      end

      # The pass's run record, as it now stands — whole, so a reader in
      # another process never sees half of it.
      #
      # @param run [RunRecord]
      # @return [void]
      sig { params(run: RunRecord).void }
      def write_run(run)
        self.class.write_whole(run_path(run.ref.number), run.to_h)
      end

      # Take a pass's run record back: a queued pass a stop dropped never
      # ran, and a record of it would read as abandoned once the driver exits.
      #
      # @param ref [IssueRef] the pass's node
      # @return [void]
      sig { params(ref: IssueRef).void }
      def remove_run(ref)
        FileUtils.rm_f(run_path(ref.number))
      end

      # @return [Pathname] `<dir>/paused`, the flag
      sig { returns(Pathname) }
      def paused_path
        @dir / PAUSED_FILE
      end

      # Whether the driver is paused: the flag is present. Read by the
      # driver on every pass, and by whatever lists or draws the record.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def paused?
        paused_path.exist?
      end

      # Set the flag: the driver's next pass derives and reports, and
      # starts nothing. A pass in flight finishes; pause never interrupts.
      #
      # @return [void]
      sig { void }
      def pause
        FileUtils.touch(paused_path)
      end

      # Lift the flag: the driver's next pass dispatches what is ready.
      #
      # @return [void]
      sig { void }
      def unpause
        FileUtils.rm_f(paused_path)
      end

      # @return [Pathname] `<dir>/wake`, the file whose mtime is the wake
      sig { returns(Pathname) }
      def wake_path
        @dir / WAKE_FILE
      end

      # Wake the driver: the file touched — made, empty, when it is not
      # there — so its mtime moves. A driver waiting between passes reads
      # it within a second and passes again; a driver from before the
      # wake never reads it, and nothing else does.
      #
      # @return [void]
      sig { void }
      def wake
        FileUtils.touch(wake_path)
      end

      # @return [Time, nil] when the driver was last woken: the wake's mtime; nil while nothing has touched it
      sig { returns(T.nilable(Time)) }
      def woken_at
        wake_path.mtime
      rescue Errno::ENOENT
        nil
      end

      # @param ref [IssueRef] the node
      # @return [Pathname] `<dir>/rework/<number>`, the node's rework request
      sig { params(ref: IssueRef).returns(Pathname) }
      def rework_path(ref)
        @dir / REWORK_DIR / ref.number.to_s
      end

      # Ask a rework of the node (dev#1334): the request written, empty —
      # the ask carries nothing but itself. The driver reads it on its
      # next pass and clears it as it dispatches the pass: one request is
      # one pass.
      #
      # @param ref [IssueRef] the node
      # @return [void]
      sig { params(ref: IssueRef).void }
      def request_rework(ref)
        path = rework_path(ref)
        FileUtils.mkdir_p(path.dirname)
        FileUtils.touch(path)
      end

      # Whether a rework of the node is asked and not yet dispatched: the
      # request is present. A record from before the requests has none.
      #
      # @param ref [IssueRef] the node
      # @return [Boolean]
      sig { params(ref: IssueRef).returns(T::Boolean) }
      def rework_requested?(ref)
        rework_path(ref).exist?
      end

      # Take the node's request back: dispatched, or no longer applicable.
      #
      # @param ref [IssueRef] the node
      # @return [void]
      sig { params(ref: IssueRef).void }
      def clear_rework(ref)
        FileUtils.rm_f(rework_path(ref))
      end

      # What a reader says of a run record of this build it dropped as
      # abandoned: the node, the build dir, and why nothing will end it.
      #
      # @param ref [IssueRef] the node whose record was in flight
      # @param from [String, nil] "owner/repo" to shorten the ref against
      # @return [String] the notice
      sig { params(ref: IssueRef, from: T.nilable(String)).returns(String) }
      def abandoned_notice(ref, from: nil)
        "{{!}} #{from ? ref.relative_to(from) : ref}: its pass under #{@dir} was abandoned — " \
          "the driver of build #{id} (pid #{@driver.pid}) is gone before it ended; no run read from it"
      end

      # What a reader says of a run record of this build whose driver is
      # gone while the pass still holds its node (dev#1222): the pass
      # goes on, and its end is read off GitHub, since no driver will
      # write it here.
      #
      # @param ref [IssueRef] the node whose pass outlived the driver
      # @param from [String, nil] "owner/repo" to shorten the ref against
      # @return [String] the notice
      sig { params(ref: IssueRef, from: T.nilable(String)).returns(String) }
      def orphaned_notice(ref, from: nil)
        pid = runs.find { |run| run.ref == ref }&.pid
        "{{!}} #{from ? ref.relative_to(from) : ref}: its pass under #{@dir} outlived its driver — " \
          "the driver of build #{id} (pid #{@driver.pid}) is gone; the pass#{pid ? " (pid #{pid})" : ""} holds the node until it ends, " \
          "and what it leaves on GitHub is then the node's state"
      end

      # Every pass this driver recorded, in no particular order.
      #
      # @return [Array<RunRecord>]
      # @raise [MalformedRunError] a `<number>.json` of another shape
      sig { returns(T::Array[RunRecord]) }
      def runs
        return [] unless @dir.directory?

        @dir.children.select { |path| path.basename.to_s.match?(RUN_FILE) }.map do |path|
          RunRecord.from_h(JSON.parse(path.read))
        rescue JSON::ParserError, KeyError, ArgumentError, TypeError, IssueRef::MalformedError => e
          raise MalformedRunError, "#{path} cannot be read as a run record: #{e.message}"
        end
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

      # When the record was last written to: the newest mtime among its
      # files — a driver that writes is young, one that stopped writing
      # is as old as its last write, whatever its `started_at` says.
      #
      # @return [Time] the directory's own mtime when it holds no file
      sig { returns(Time) }
      def last_write_at
        @dir.children.map(&:mtime).max || @dir.mtime
      end

      # Whether the next driver to start removes this record (dev#1196):
      # its driver has finished or is abandoned — a running one is kept
      # whatever its age — and its last write is older than the TTL.
      #
      # @param ttl [Dev::CacheTtl] how long a record is kept after its last write
      # @param now [Time]
      # @return [Boolean]
      sig { params(ttl: Dev::CacheTtl, now: Time).returns(T::Boolean) }
      def stale?(ttl:, now:)
        status != Status::Running && ttl.expired?(last_write_at, now:)
      end

      # Remove the record: its directory and everything in it.
      #
      # @return [void]
      sig { void }
      def remove
        FileUtils.rm_rf(@dir)
      end
    end
  end
end
