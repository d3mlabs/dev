# typed: strict
# frozen_string_literal: true

require "dev/runner_family/id"
require "dev/runner_role"
require "dev/value_equality"
require_relative "host_name"

module Dev
  module Fleet
    # A fleet's **management slot** on a host (dev#1208): the one runner
    # per fleet, enrolled at the fleet repo by `dev runner join
    # <owner/fleet> --as <name>`, through which the fleet's deploy lands
    # `dev runner apply` on the host. Its family is `<owner/fleet>:fleet`
    # (RunnerRole::MANAGEMENT_NAME), one slot; its labels are `fleet`,
    # which the deploy's `runs-on` demands, and `host-<name>`, which says
    # which host — the fleet repo's runners, read by label, are the
    # fleet's list of its hosts. Its service runs as the operator, the
    # identity that converges the host: on a Mac the per-user
    # LaunchAgent, on Linux a system unit with the operator as its user.
    #
    # Named by no pool: the plan writes it under each host as
    # `management: <owner/fleet>:fleet` (Plan), derived from the
    # generation, and a pools file spelling it as a pool is refused.
    # `plan` and `apply` observe it (Diff::Management) and never enroll,
    # amend or retire it — the slot is the deploy's own hands, which
    # `join` alone makes and `unregister` alone removes.
    class Management
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The label the deploy's job demands of the slot.
      LABEL = "fleet"

      # The fleet repo, "owner/repo".
      sig { returns(String) }
      attr_reader :fleet

      # @param fleet [String] the fleet repo, "owner/repo"
      sig { params(fleet: String).void }
      def initialize(fleet:)
        @fleet = fleet
      end

      # The family's id: `<owner/fleet>:fleet`.
      #
      # @return [Dev::RunnerFamily::Id]
      sig { returns(RunnerFamily::Id) }
      def id
        RunnerFamily::Id.new(scope: @fleet, role: RunnerRole::MANAGEMENT_NAME)
      end

      # The one slot's id: `<owner/fleet>:fleet:1`.
      #
      # @return [Dev::RunnerFamily::Id]
      sig { returns(RunnerFamily::Id) }
      def slot_id
        id.at_slot(1)
      end

      # The slot's labels on a host: `fleet` and `host-<name>`.
      #
      # @param host_name [HostName]
      # @return [Array<String>]
      sig { params(host_name: HostName).returns(T::Array[String]) }
      def labels(host_name)
        [LABEL, host_name.label]
      end

      # The slot's role on a host (RunnerRole.management).
      #
      # @param host_name [HostName]
      # @return [Dev::RunnerRole]
      sig { params(host_name: HostName).returns(RunnerRole) }
      def role(host_name)
        RunnerRole.management(labels: labels(host_name))
      end

      # The verb that makes the slot on a host, as a remedy spells it.
      #
      # @return [String]
      sig { returns(String) }
      def join_command
        "dev runner join #{@fleet}"
      end

      # @return [String] the family's id
      sig { returns(String) }
      def to_s
        id.to_s
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@fleet]
      end
    end
  end
end
