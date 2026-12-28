# typed: strict
# frozen_string_literal: true

require "dev/deps/artifact_store"
require "dev/deps/gh_integration"
require "dev/deps/lockfile_store"
require "dev/lifecycle/release_tag"
require "dev/runner_role"
require_relative "pinned_project"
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
        pins = gh_pins
        pin = pins.find { |candidate| candidate.name == address.project }
        if pin.nil?
          raise UnpinnedProjectError,
            "#{unpinned(address.project, pins)} — a pool's role is read from the project's roles archive, pinned in " \
              "dependencies.rb (`gh \"<owner>/#{address.project}\", \"^1\", assets: \"#{address.project}-roles-*.zip\"`)"
        end

        tree = @store.tree(Deps::GhIntegration.tree_key(pin))
        if tree.nil?
          raise NotInstalledError,
            "#{address.project}'s roles archive (#{pin.metadata[RunnerRole::PIN_REPO_KEY]} at #{pin.version}) is pinned but not " \
              "installed — run `dev deps install`"
        end

        @reader.read(address, tree: tree, pin: pin)
      end

      # @param project [String]
      # @return [PinnedProject]
      # @raise [RoleSource::UnpinnedProjectError]
      sig { override.params(project: String).returns(PinnedProject) }
      def pinned(project)
        pins = gh_pins
        pin = pins.find { |candidate| candidate.name == project }
        raise UnpinnedProjectError, unpinned(project, pins) if pin.nil?

        PinnedProject.new(name: project, repo: pin.metadata.fetch(RunnerRole::PIN_REPO_KEY), version: version_of(pin))
      end

      private

      # The lock's gh pins: the projects whose roles and workflows a
      # pools file may name.
      #
      # @return [Array<Dev::Deps::Dependency>]
      sig { returns(T::Array[Deps::Dependency]) }
      def gh_pins
        @lock_store.read.of(RunnerRole::PIN_INTEGRATION)
      end

      # The fact a missing pin is refused with: what the lock does pin.
      #
      # @param project [String] the pin's name
      # @param pins [Array<Dev::Deps::Dependency>] the lock's gh pins
      # @return [String]
      sig { params(project: String, pins: T::Array[Deps::Dependency]).returns(String) }
      def unpinned(project, pins)
        pinned = pins.empty? ? "none" : pins.map(&:name).join(", ")
        "the lock pins no gh release named #{project} (it pins: #{pinned})"
      end

      # The version a gh pin holds, as a version word: a release pin's
      # version is its tag (`v1.3.0`), and the series is the version's.
      #
      # @param pin [Dev::Deps::Dependency]
      # @return [String]
      sig { params(pin: Deps::Dependency).returns(String) }
      def version_of(pin)
        pin.version.to_s.delete_prefix(Lifecycle::ReleaseTag::PREFIX)
      end
    end
  end
end
