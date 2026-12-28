# typed: strict
# frozen_string_literal: true

require "dev/runner_family/id"
require "dev/value_equality"
require_relative "admitted_workflow"
require_relative "host"
require_relative "pool"

module Dev
  module Fleet
    # A fleet's declaration, whole: every pool an owner runs (Pool, keyed
    # by family id), every host they run on (Host, the `hosts:` block),
    # and per runner group the workflows it admits (AdmittedWorkflow, the
    # group's `workflows:`). The source the `fleet` target is built from;
    # the plan is its derived, versioned form (Plan).
    #
    # Owns what spans pools. A pool is on a declared host or on none:
    # every name under a pool's `hosts:` has a line under the file's
    # `hosts:` block, which is where a host's facts live and the one
    # place a host is added to the fleet. One pool per id. Two pools in
    # one runner group agree on its visibility, since the group has one.
    # A group's `workflows:` sits under a group that has a pool — the
    # group exists for its pools — and names each workflow once.
    class PoolsFile
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A pool names a host the `hosts:` block has no line for.
      class UndeclaredHostError < ArgumentError; end

      # Two pools with one id.
      class DuplicatePoolError < ArgumentError; end

      # Two pools in one group, one `selected` and one `all`.
      class GroupVisibilityConflictError < ArgumentError; end

      # A group's `workflows:` under a group no pool is in.
      class WorkflowsWithoutPoolError < ArgumentError; end

      # One workflow twice in a group's `workflows:`.
      class DuplicateWorkflowError < ArgumentError; end

      # The file's key of the hosts block, reserved: no org is named `hosts`.
      HOSTS_KEY = "hosts"

      # A group's key of its admitted workflows, reserved: no role in a
      # group is named `workflows`.
      WORKFLOWS_KEY = "workflows"

      # In declaration order.
      sig { returns(T::Array[Pool]) }
      attr_reader :pools

      # By name, in declaration order.
      sig { returns(T::Hash[String, Host]) }
      attr_reader :hosts

      # @param pools [Array<Pool>]
      # @param hosts [Array<Host>]
      # @param workflows [Hash{Dev::RunnerFamily::Id => Array<AdmittedWorkflow>}] each group's
      #   `workflows:`, by the group's prefix id; a group absent admits nothing of its own
      # @raise [UndeclaredHostError]
      # @raise [DuplicatePoolError]
      # @raise [GroupVisibilityConflictError]
      # @raise [WorkflowsWithoutPoolError]
      # @raise [DuplicateWorkflowError]
      sig { params(pools: T::Array[Pool], hosts: T::Array[Host], workflows: T::Hash[RunnerFamily::Id, T::Array[AdmittedWorkflow]]).void }
      def initialize(pools:, hosts:, workflows: {})
        @pools = T.let(pools.dup.freeze, T::Array[Pool])
        @hosts = T.let(hosts.to_h { |host| [host.name, host] }.freeze, T::Hash[String, Host])
        @workflows = T.let(workflows.transform_values { |admitted| admitted.dup.freeze }.freeze, T::Hash[RunnerFamily::Id, T::Array[AdmittedWorkflow]])
        validate_unique!
        validate_hosts_declared!
        validate_group_visibility!
        validate_workflows_in_pooled_groups!
        validate_workflows_unique!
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

      # The workflows a group admits, in declaration order; none for a
      # group whose key carries no `workflows:`.
      #
      # @param group [Dev::RunnerFamily::Id] the group's prefix id, one of #groups' keys
      # @return [Array<AdmittedWorkflow>]
      sig { params(group: RunnerFamily::Id).returns(T::Array[AdmittedWorkflow]) }
      def workflows_of(group)
        @workflows.fetch(group, [])
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@pools, @hosts, @workflows]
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

      # @return [void]
      # @raise [WorkflowsWithoutPoolError]
      sig { void }
      def validate_workflows_in_pooled_groups!
        pooled = groups.keys
        @workflows.each_key do |group|
          next if pooled.include?(group)

          raise WorkflowsWithoutPoolError,
            "group #{group}: `#{WORKFLOWS_KEY}:` admits callers to a group no pool is in — a runner group is its pools', so give " \
              "it one (`#{group}: <role>: { … }`) or drop the key"
        end
      end

      # @return [void]
      # @raise [DuplicateWorkflowError]
      sig { void }
      def validate_workflows_unique!
        @workflows.each do |group, admitted|
          duplicates = admitted.tally.select { |_workflow, count| count > 1 }.keys
          next if duplicates.empty?

          raise DuplicateWorkflowError, "group #{group}: `#{WORKFLOWS_KEY}:` names `#{duplicates.join("`, `")}` more than once"
        end
      end
    end
  end
end
