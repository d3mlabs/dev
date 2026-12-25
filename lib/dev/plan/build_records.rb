# typed: strict
# frozen_string_literal: true

require "pathname"
require "set"
require_relative "../cache_ttl"
require_relative "build_record"
require_relative "dispatch"
require_relative "issue_ref"
require_relative "run"
require_relative "state_home"

module Dev
  module Plan
    # This machine's build records (dev#1155): one directory per local
    # driver under `$XDG_STATE_HOME/dev/plan-builds`, named by its
    # dispatch id. A driver creates its own here; `dev plan watch` lists
    # them newest first and finds one by ref (its newest build) or by id;
    # a board finds a sub-plan's record by the dispatch id the parent's
    # stream names; the local executor and `graph` read every record's
    # run records for a node's latest local run (dev#1179); a driver
    # that starts prunes the stale ones (dev#1196). A directory without
    # a readable `driver.json` is not a record and is passed over.
    class BuildRecords
      extend T::Sig

      # The directory under the state home.
      DIR_NAME = "plan-builds"
      # What the executor sets on a sub-plan's driver, so the child's
      # record lands beside its parent's whatever its environment says.
      DIR_ENV = "DEV_PLAN_BUILDS_DIR"
      # The shape of a dispatch id, by which `watch <ref>` tells an id
      # from a ref.
      ID = /\A\d{8}T\d{6}Z-\h{#{Dispatch::ID_NONCE_BYTES * 2}}\z/

      sig { returns(Pathname) }
      attr_reader :root

      # @param root [Pathname] where the records live
      sig { params(root: Pathname).void }
      def initialize(root:)
        @root = root
      end

      class << self
        extend T::Sig

        # @param env [Hash{String => String, nil}] the process environment
        # @return [Pathname] `$DEV_PLAN_BUILDS_DIR` when a parent driver set
        #   it, else `$XDG_STATE_HOME/dev/plan-builds`
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(Pathname) }
        def default_root(env:)
          inherited = env[DIR_ENV]
          return Pathname(inherited) if inherited && !inherited.empty?

          StateHome.dir(env:) / DIR_NAME
        end

        # @param text [String] as typed
        # @return [Boolean] whether it is a dispatch id, not a ref
        sig { params(text: String).returns(T::Boolean) }
        def id?(text)
          text.match?(ID)
        end
      end

      # A new record for a driver starting now.
      #
      # @param id [String] the driver's dispatch id
      # @param driver [BuildRecord::Driver]
      # @return [BuildRecord]
      sig { params(id: String, driver: BuildRecord::Driver).returns(BuildRecord) }
      def create(id:, driver:)
        BuildRecord.create(dir: dir(id), driver: driver)
      end

      # Where a driver's record is or will be — what a watcher opens the
      # driver's log under before the driver writes its facts there.
      #
      # @param id [String] a dispatch id
      # @return [Pathname] `<root>/<id>`
      sig { params(id: String).returns(Pathname) }
      def dir(id)
        @root / id
      end

      # Every record, newest first.
      #
      # @return [Array<BuildRecord>]
      sig { returns(T::Array[BuildRecord]) }
      def all
        return [] unless @root.directory?

        records = @root.children.select(&:directory?).filter_map do |dir|
          BuildRecord.open(dir)
        rescue BuildRecord::MissingDriverError
          nil
        end
        records.sort_by { |record| [record.driver.started_at, record.id] }.reverse
      end

      # @param id [String] a dispatch id
      # @return [BuildRecord, nil] the record of that driver, when it exists
      sig { params(id: String).returns(T.nilable(BuildRecord)) }
      def record(id)
        dir = dir(id)
        return nil unless (dir / BuildRecord::DRIVER_FILE).file?

        BuildRecord.open(dir)
      end

      # @param ref [IssueRef]
      # @return [BuildRecord, nil] the newest record of a driver of that ref
      sig { params(ref: IssueRef).returns(T.nilable(BuildRecord)) }
      def newest(ref)
        all.find { |record| record.driver.ref == ref }
      end

      # Remove every stale record (dev#1196): one whose driver finished
      # or is abandoned and whose newest file is older than the TTL. A
      # running record is kept whatever its age, so the machine's memory
      # of its builds is bounded by the TTL and nothing still being
      # written is lost. The verdict is the readback: a record counts as
      # removed once its directory is gone.
      #
      # @param ttl [Dev::CacheTtl] how long a finished or abandoned record is kept after its last write
      # @param now [Time]
      # @return [Array<BuildRecord>] the records removed, newest first
      sig { params(ttl: Dev::CacheTtl, now: Time).returns(T::Array[BuildRecord]) }
      def prune(ttl:, now:)
        all.select { |record| record.stale?(ttl:, now:) }.select do |record|
          record.remove
          !record.dir.exist?
        end
      end

      # The latest local run of each ref asked, read off every record on
      # this machine (dev#1179): whichever driver dispatched the pass,
      # the newest dispatched run record of the ref answers. A record
      # still in flight whose driver is gone is abandoned — the driver
      # died between the dispatch and the end, and nothing will write
      # the end — so it answers nothing and is told to the block, the
      # next newest standing in; a ref with no record has no entry.
      #
      # @param refs [Array<IssueRef>] the nodes and sub-plans asked about
      # @yieldparam ref [IssueRef] a ref whose newest record was abandoned
      # @yieldparam record [BuildRecord] the build whose driver left it
      # @return [Hash{IssueRef => Run}]
      # @raise [BuildRecord::MalformedRunError] a run record of another shape
      sig do
        params(refs: T::Array[IssueRef], abandoned: T.nilable(T.proc.params(ref: IssueRef, record: BuildRecord).void))
          .returns(T::Hash[IssueRef, Run])
      end
      def latest_runs(refs, &abandoned)
        wanted = refs.to_set
        recorded = all.flat_map { |record| record.runs.select { |run| wanted.include?(run.ref) }.map { |run| [record, run] } }
        # Newest dispatched first; two in one second are told apart by the build's id, an instant and a nonce.
        recorded = recorded.sort_by { |record, run| [run.dispatched_at, record.id] }.reverse
        latest = T.let({}, T::Hash[IssueRef, Run])
        recorded.each do |record, run|
          next if latest.key?(run.ref)

          if !run.completed? && !record.alive?
            abandoned&.call(run.ref, record)
            next
          end

          latest[run.ref] = run.run
        end
        latest
      end
    end
  end
end
