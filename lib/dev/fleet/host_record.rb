# typed: strict
# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require "dev/host_probe_guard"
require "dev/value_equality"
require_relative "host_name"

module Dev
  module Fleet
    # What a host keeps of having joined a fleet (dev#1208): the name the
    # fleet knows it by (HostName — the key its share of every plan is
    # found under), the fleet, the registration id of the management slot
    # `dev runner join` enrolled, and when. One record per fleet, so a
    # host in two fleets keeps two (Store): the name is per fleet, as the
    # management slot is. Read by `plan`, `apply` and `status` to name
    # the host instead of its hostname, and by `register` to name the
    # slots it enrolls; written by `join` alone, and left when the
    # management slot is unregistered — `status` then names the fleet the
    # host left.
    class HostRecord
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The file is not a host record: a key missing or of another shape.
      class MalformedRecordError < RuntimeError; end

      FLEET_KEY = "fleet"
      NAME_KEY = "name"
      REGISTRATION_ID_KEY = "registration_id"
      JOINED_AT_KEY = "joined_at"

      # The fleet repo, "owner/repo".
      sig { returns(String) }
      attr_reader :fleet

      sig { returns(HostName) }
      attr_reader :name

      # GitHub's id for the management slot's registration (`.runner`'s
      # agentId): what tells this host's slot from another host's under
      # the same `host-<name>` label.
      sig { returns(Integer) }
      attr_reader :registration_id

      sig { returns(Time) }
      attr_reader :joined_at

      # @param fleet [String] the fleet repo, "owner/repo"
      # @param name [HostName]
      # @param registration_id [Integer]
      # @param joined_at [Time]
      sig { params(fleet: String, name: HostName, registration_id: Integer, joined_at: Time).void }
      def initialize(fleet:, name:, registration_id:, joined_at:)
        @fleet = fleet
        @name = name
        @registration_id = registration_id
        @joined_at = joined_at
      end

      class << self
        extend T::Sig

        # The record a file holds.
        #
        # @param text [String] the file's bytes
        # @return [HostRecord]
        # @raise [MalformedRecordError]
        sig { params(text: String).returns(HostRecord) }
        def parse(text)
          record = JSON.parse(text)
          raise MalformedRecordError, "not a host record: expected a mapping, got #{record.inspect}" unless record.is_a?(Hash)

          new(
            fleet: string(record, FLEET_KEY), name: HostName.new(string(record, NAME_KEY)),
            registration_id: Integer(record[REGISTRATION_ID_KEY]), joined_at: Time.iso8601(string(record, JOINED_AT_KEY)),
          )
        rescue JSON::ParserError, ArgumentError, TypeError, HostName::NotALabelError => e
          raise MalformedRecordError, "not a host record: #{e.message}"
        end

        private

        # @param record [Hash]
        # @param key [String]
        # @return [String]
        # @raise [MalformedRecordError]
        sig { params(record: T::Hash[T.untyped, T.untyped], key: String).returns(String) }
        def string(record, key)
          value = record[key]
          return value if value.is_a?(String)

          raise MalformedRecordError, "not a host record: `#{key}` is #{value.inspect}, expected a string"
        end
      end

      # The record as written.
      #
      # @return [String]
      sig { returns(String) }
      def to_json
        JSON.pretty_generate(
          FLEET_KEY => @fleet, NAME_KEY => @name.to_s, REGISTRATION_ID_KEY => @registration_id, JOINED_AT_KEY => @joined_at.utc.iso8601,
        ) + "\n"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@fleet, @name, @registration_id, @joined_at]
      end

      # Where a host's records live: one JSON file per fleet under the
      # operator's dev config (`$XDG_CONFIG_HOME/dev/fleets/`,
      # `~/.config/dev/fleets/` by default — the operator's, since the
      # management slot is the operator's enrollment), named by the fleet
      # with its `/` spelled `--`. The default dir is a fact of this
      # machine, read at the first use through HostProbeGuard: a test
      # reaching it names the `dir:` to inject instead of reading the
      # developer's own fleet records.
      class Store
        extend T::Sig

        DIR_NAME = "fleets"
        SEPARATOR = "--"

        # @param dir [String, nil] the records' directory; this machine's by default
        sig { params(dir: T.nilable(String)).void }
        def initialize(dir: nil)
          @dir = dir
        end

        class << self
          extend T::Sig

          # `$XDG_CONFIG_HOME/dev/fleets`, `~/.config/dev/fleets` without the variable.
          #
          # @return [String]
          sig { returns(String) }
          def default_dir
            File.join(ENV.fetch("XDG_CONFIG_HOME", File.join(Dir.home, ".config")), "dev", DIR_NAME)
          end
        end

        # The record of one fleet; nil when the host never joined it.
        #
        # @param fleet [String] the fleet repo, "owner/repo"
        # @return [HostRecord, nil]
        # @raise [MalformedRecordError]
        sig { params(fleet: String).returns(T.nilable(HostRecord)) }
        def read(fleet)
          path = path_of(fleet)
          File.exist?(path) ? HostRecord.parse(File.read(path)) : nil
        end

        # Every fleet this host joined, by fleet.
        #
        # @return [Array<HostRecord>]
        # @raise [MalformedRecordError]
        sig { returns(T::Array[HostRecord]) }
        def all
          Dir.glob(File.join(dir, "*.json")).sort.map { |path| HostRecord.parse(File.read(path)) }
        end

        # The name this host goes by: the record's for `fleet` when one is
        # kept; with no fleet asked, the one record's name when the host
        # joined exactly one fleet. nil otherwise — the caller falls back
        # to the hostname.
        #
        # @param fleet [String, nil] the fleet whose name is wanted
        # @return [HostName, nil]
        # @raise [MalformedRecordError]
        sig { params(fleet: T.nilable(String)).returns(T.nilable(HostName)) }
        def host_name(fleet: nil)
          return read(fleet)&.name if fleet

          records = all
          records.length == 1 ? T.must(records.first).name : nil
        end

        # @param record [HostRecord]
        # @return [void]
        sig { params(record: HostRecord).void }
        def write!(record)
          FileUtils.mkdir_p(dir)
          File.write(path_of(record.fleet), record.to_json)
        end

        private

        # The records' directory: as given, else this machine's, read once.
        #
        # @return [String]
        # @raise [Dev::HostProbeGuard::ProbedError] under the test harness, when no dir was given
        sig { returns(String) }
        def dir
          @dir ||= HostProbeGuard.probe("Fleet::HostRecord::Store.default_dir", inject: "dir:") { Store.default_dir }
        end

        # @param fleet [String]
        # @return [String] the record's path
        sig { params(fleet: String).returns(String) }
        def path_of(fleet)
          File.join(dir, "#{fleet.gsub("/", SEPARATOR)}.json")
        end
      end
    end
  end
end
