# typed: strict
# frozen_string_literal: true

require "dev/runner_role"
require_relative "pinned_project"

module Dev
  module Fleet
    # The port the planner reads the fleet's lock through: the declaration
    # a `role: <project>:<name>` names, as the lock pins it (#read), and
    # the version a group's `workflows:` entry derives its ref from
    # (#pinned). LockedRoles answers from the lock and the store; a test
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

      # The project at the version the lock pins it: what a group's
      # admitted workflow of that project is pinned at.
      #
      # @param project [String] the pin's name (`ai-flow`)
      # @return [PinnedProject]
      # @raise [UnpinnedProjectError] when the lock pins no gh release by that name
      sig { abstract.params(project: String).returns(PinnedProject) }
      def pinned(project); end
    end
  end
end
