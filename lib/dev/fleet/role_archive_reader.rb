# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/deps/dependency"
require "dev/runner_role"

module Dev
  module Fleet
    # What LockedRoles reads one role's file through once it has found
    # the archive's tree and the pin: the `runner_roles:` grammar applied
    # to `<tree>/<name>.yml`. The grammar is the shell's
    # (Cli::RoleArchiveLoader includes this), so the fleet names the
    # contract and the composition root hands the implementation in.
    module RoleArchiveReader
      extend T::Sig
      extend T::Helpers
      abstract!

      # The declaration at the address, read from the archive's tree.
      #
      # @param address [Dev::RunnerRole::Address::Pinned] the role, in the project the pin names
      # @param tree [Pathname] the archive as the store holds it
      # @param pin [Dev::Deps::Dependency] the lock's gh pin of the project, whose repo and version the role binds to
      # @return [Dev::RunnerRole::AddressedDeclaration] its address carrying the version pinned
      # @raise [RoleSource::RoleError] the archive publishes no such role, or not as one declaration
      sig { abstract.params(address: RunnerRole::Address::Pinned, tree: Pathname, pin: Deps::Dependency).returns(RunnerRole::AddressedDeclaration) }
      def read(address, tree:, pin:); end
    end
  end
end
