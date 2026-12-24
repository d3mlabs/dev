# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "build_record"
require_relative "dispatch"
require_relative "issue_ref"
require_relative "state_home"

module Dev
  module Plan
    # This machine's build records (dev#1155): one directory per local
    # driver under `$XDG_STATE_HOME/dev/plan-builds`, named by its
    # dispatch id. A driver creates its own here; `dev plan watch` lists
    # them newest first and finds one by ref (its newest build) or by id;
    # a board finds a sub-plan's record by the dispatch id the parent's
    # stream names. A directory without a readable `driver.json` is not
    # a record and is passed over.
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
    end
  end
end
