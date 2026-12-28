# typed: strict
# frozen_string_literal: true

require "dev/runner_role"
require_relative "pinned_project"
require_relative "role_source"

module Dev
  module Fleet
    # The role source Lifecycle::Ports holds until the composition root
    # hands it LockedRoles: one that reads nothing. Ports is built in
    # tests and by verbs that never build a fleet, and a fleet target
    # reaching this is a dev wiring bug — the lock and the store are the
    # shell's to wire (Cli::Runner), not a dev.yml error.
    class NoLockRoles < RoleSource
      extend T::Sig

      # A pinned role was asked of a Ports no lock was wired into.
      class NotWiredError < StandardError; end

      # @param address [Dev::RunnerRole::Address::Pinned]
      # @return [Dev::RunnerRole::AddressedDeclaration] never
      # @raise [NotWiredError]
      sig { override.params(address: RunnerRole::Address::Pinned).returns(RunnerRole::AddressedDeclaration) }
      def read(address)
        raise NotWiredError,
          "`role: #{address}` needs the lock's roles, and this Ports was built without one — the composition root wires " \
            "Fleet::LockedRoles as `roles:`"
      end

      # @param project [String]
      # @return [PinnedProject] never
      # @raise [NotWiredError]
      sig { override.params(project: String).returns(PinnedProject) }
      def pinned(project)
        raise NotWiredError,
          "a group's `workflows:` entry naming #{project} needs the lock's pins, and this Ports was built without one — the " \
            "composition root wires Fleet::LockedRoles as `roles:`"
      end
    end
  end
end
