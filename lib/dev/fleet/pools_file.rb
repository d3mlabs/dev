# typed: strict
# frozen_string_literal: true

require "dev/runner_family/id"
require "dev/value_equality"
require_relative "host"
require_relative "pool"

module Dev
  module Fleet
    # A fleet's declaration, whole: every pool an owner runs (Pool, keyed
    # by family id) and every host they run on (Host, the `hosts:` block).
    # The source the `fleet` target is built from; the plan is its
    # derived, versioned form (Plan).
    #
    # Owns what spans pools. A pool is on a declared host or on none:
    # every name under a pool's `hosts:` has a line under the file's
    # `hosts:` block, which is where a host's facts live and the one
    # place a host is added to the fleet. One pool per id. Two pools in
    # one runner group agree on its visibility, since the group has one.
    class PoolsFile
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A pool names a host the `hosts:` block has no line for.
      class UndeclaredHostError < ArgumentError; end

      # Two pools with one id.
      class DuplicatePoolError < ArgumentError; end

      # Two pools in one group, one `selected` and one `all`.
      class GroupVisibilityConflictError < ArgumentError; end

      # The file's key of the hosts block, reserved: no org is named `hosts`.
      HOSTS_KEY = "hosts"

      # In declaration order.
      sig { returns(T::Array[Pool]) }
      attr_reader :pools

      # By name, in declaration order.
      sig { returns(T::Hash[String, Host]) }
      attr_reader :hosts

      # @param pools [Array<Pool>]
      # @param hosts [Array<Host>]
      # @raise [UndeclaredHostError]
      # @raise [DuplicatePoolError]
      # @raise [GroupVisibilityConflictError]
      sig { params(pools: T::Array[Pool], hosts: T::Array[Host]).void }
      def initialize(pools:, hosts:)
        @pools = T.let(pools.dup.freeze, T::Array[Pool])
        @hosts = T.let(hosts.to_h { |host| [host.name, host] }.freeze, T::Hash[String, Host])
        validate_unique!
        validate_hosts_declared!
        validate_group_visibility!
      end

      # The org pools by their group, in declaration order — what the
      # plan writes per group.
      #
      # @return [Hash{Dev::RunnerFamily::Id => Array<Pool>}] the group's prefix id to its pools
      sig { returns(T::Hash[RunnerFamily::Id, T::Array[Pool]]) }
      def groups
        @pools.select(&:org_scoped?).group_by { |pool| T.must(pool.group) }
      end

      # The pools a host carries, in declaration order.
      #
      # @param host [Host] one of #hosts
      # @return [Array<Pool>]
      sig { params(host: Host).returns(T::Array[Pool]) }
      def pools_on(host)
        @pools.select { |pool| pool.hosts.key?(host.name) }
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@pools, @hosts]
      end

      private

      # @return [void]
      # @raise [DuplicatePoolError]
      sig { void }
      def validate_unique!
        duplicates = @pools.map(&:id).tally.select { |_id, count| count > 1 }.keys
        return if duplicates.empty?

        raise DuplicatePoolError, "pool #{duplicates.join(", ")} is declared more than once"
      end

      # @return [void]
      # @raise [UndeclaredHostError]
      sig { void }
      def validate_hosts_declared!
        @pools.each do |pool|
          undeclared = pool.hosts.keys.reject { |name| @hosts.key?(name) }
          next if undeclared.empty?

          raise UndeclaredHostError,
            "pool #{pool}: `hosts:` names #{undeclared.join(", ")}, which has no line under the file's `#{HOSTS_KEY}:` — a host " \
              "joins the fleet there (`#{HOSTS_KEY}: { #{T.must(undeclared.first)}: {} }`), with its facts"
        end
      end

      # @return [void]
      # @raise [GroupVisibilityConflictError]
      sig { void }
      def validate_group_visibility!
        groups.each do |group, pools|
          visibilities = pools.map(&:visibility).uniq
          next if visibilities.one?

          raise GroupVisibilityConflictError,
            "group #{group}: its pools disagree on `visibility:` (#{pools.map { |pool| "#{pool.id.role}: #{pool.visibility}" }.join(", ")}) " \
              "— a runner group has one visibility"
        end
      end
    end
  end
end
