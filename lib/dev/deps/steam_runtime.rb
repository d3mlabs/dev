# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/lifecycle/platform"
require "dev/lifecycle/runtime"
require_relative "artifact_store"
require_relative "dependency"
require_relative "steam_integration"

module Dev
  module Deps
    # The steam integration's side of Lifecycle::Runtime: a depot pin
    # materialises a game root — the install under its tree in the store
    # (`<depot>/<buildid>/install`, SteamIntegration's layout) — executing
    # the platform SteamCMD was forced to for it (SteamIntegration.platform_of).
    # `dev run` places a build's exported peers into that root before
    # launching against it.
    class SteamRuntime
      extend T::Sig
      include Lifecycle::Runtime

      # The depot is pinned but its tree is not in this host's store.
      class NotInstalledError < StandardError; end

      # @param store [ArtifactStore] where the depot's tree lives
      sig { params(store: ArtifactStore).void }
      def initialize(store:)
        @store = store
      end

      # @param pin [Dependency] a locked steam depot
      # @return [Pathname] the depot's install directory
      # @raise [NotInstalledError]
      sig { override.params(pin: Dependency).returns(Pathname) }
      def root_of(pin)
        tree = @store.tree(SteamIntegration.tree_key(pin)) ||
          raise(NotInstalledError, "#{pin.name}@#{pin.version} is pinned but not installed on this host — run `dev up`")
        tree / SteamIntegration::SERVER_SUBDIR
      end

      # @param pin [Dependency] a locked steam depot
      # @return [Lifecycle::Platform]
      # @raise [SteamIntegration::MissingTargetsError]
      # @raise [SteamIntegration::SeveralTargetsError]
      sig { override.params(pin: Dependency).returns(Lifecycle::Platform) }
      def platform_of(pin)
        SteamIntegration.platform_of(pin)
      end
    end
  end
end
