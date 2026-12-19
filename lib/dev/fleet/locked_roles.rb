# typed: strict
# frozen_string_literal: true

require "dev/deps/artifact_store"
require "dev/deps/gh_integration"
require "dev/deps/lockfile_store"
require "dev/runner_role"
require_relative "role_archive_reader"
require_relative "role_source"

module Dev
  module Fleet
    # The roles the fleet's lock pins: `role: ai-flow:agent` is read from
    # the gh pin named `ai-flow` — its roles archive, where `dev deps
    # install` unpacked it in the store — through the archive reader.
    # Nothing is asked of GitHub: the lock says which version, the store
    # holds the bytes, so the plan of a lock is the same on every machine
    # that installed it.
    #
    # The lock store, the artifact store and the reader are fixed for a
    # checkout and so are constructor-owned; the address is per call.
    class LockedRoles < RoleSource
      extend T::Sig
      # @param lock_store [Dev::Deps::LockfileStore] the fleet's lock
      # @param store [Dev::Deps::ArtifactStore] where installed trees are
      # @param reader [RoleArchiveReader] the `runner_roles:` grammar over a file in the tree
      sig { params(lock_store: Deps::LockfileStore, store: Deps::ArtifactStore, reader: RoleArchiveReader).void }
      def initialize(lock_store:, store:, reader:)
        super()
        @lock_store = lock_store
        @store = store
        @reader = reader
      end

      # @param address [Dev::RunnerRole::Address::Pinned]
      # @return [Dev::RunnerRole::AddressedDeclaration]
      # @raise [RoleSource::UnpinnedProjectError]
      # @raise [RoleSource::NotInstalledError]
      # @raise [RoleSource::RoleError] what the reader refuses
      sig { override.params(address: RunnerRole::Address::Pinned).returns(RunnerRole::AddressedDeclaration) }
      def read(address)
        pin = pin_of(address.project)
        tree = @store.tree(Deps::GhIntegration.tree_key(pin))
        if tree.nil?
          raise NotInstalledError,
            "#{address.project}'s roles archive (#{pin.metadata[RunnerRole::PIN_REPO_KEY]} at #{pin.version}) is pinned but not " \
              "installed — run `dev deps install`"
        end

        @reader.read(address, tree: tree, pin: pin)
      end

      private

      # The lock's gh pin named as the address names its project.
      #
      # @param project [String] the pin's name
      # @return [Dev::Deps::Dependency]
      # @raise [RoleSource::UnpinnedProjectError]
      sig { params(project: String).returns(Deps::Dependency) }
      def pin_of(project)
        pins = @lock_store.read.of(RunnerRole::PIN_INTEGRATION)
        pin = pins.find { |candidate| candidate.name == project }
        return pin if pin

        pinned = pins.empty? ? "none" : pins.map(&:name).join(", ")
        raise UnpinnedProjectError,
          "the lock pins no gh release named #{project} (it pins: #{pinned}) — a pool's role is read from the project's roles " \
            "archive, pinned in dependencies.rb (`gh \"<owner>/#{project}\", \"^1\", assets: \"#{project}-roles-*.zip\"`)"
      end
    end
  end
end
