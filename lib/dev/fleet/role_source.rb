# typed: strict
# frozen_string_literal: true

require "dev/runner_role"

module Dev
  module Fleet
    # The port the planner reads a pool's pinned role through: the
    # declaration a `role: <project>:<name>` names, as the fleet's lock
    # pins it. LockedRoles answers from the lock and the store; a test
    # answers from a table. NoLockRoles is what Ports holds until the
    # composition root wires one.
    #
    # Every refusal is a RoleError, so the planner names the pool and
    # the line over the reason without knowing which reason it is.
    class RoleSource
      extend T::Sig
      extend T::Helpers
      abstract!

      # The role cannot be read: the base every source's and reader's
      # refusal descends from.
      class RoleError < RuntimeError; end

      # The lock pins no gh release of the project the address names.
      class UnpinnedProjectError < RoleError; end

      # The lock pins the project, but its roles archive is not in the
      # store: `dev deps install` has not run since the lock moved.
      class NotInstalledError < RoleError; end

      # The declaration at the address, bound to the pin's repo and version.
      #
      # @param address [Dev::RunnerRole::Address::Pinned] the role, in the project the pin names
      # @return [Dev::RunnerRole::AddressedDeclaration] its address carrying the version pinned
      # @raise [RoleError]
      sig { abstract.params(address: RunnerRole::Address::Pinned).returns(RunnerRole::AddressedDeclaration) }
      def read(address); end
    end
  end
end
