# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "dependency"
require_relative "lockfile"
require_relative "package_version"
require_relative "scoped_declaration"
require_relative "version_scheme"

module Dev
  module Deps
    # Whether a pin the lock records answers a declaration the manifest
    # makes: the same group, the same scope (host, env), the same declared
    # source, and a version the declaration still asks for — the revision
    # it addresses, or one its requirement admits under the integration's
    # scheme.
    #
    # The one place a pin is read against a declaration. A re-lock asks it
    # to tell a pin it may keep from one whose declaration changed
    # (PinCarryover); the install guard asks it whether the lock still
    # answers the manifest (LockfileService#drift). Neither records the
    # answer: conformance is computed from the two, never stored in either.
    class PinService
      extend T::Sig

      # Per channel, the metadata key under which a pin records the source
      # its declaration named (PackageId#source): brew's tap, a git or
      # GitHub repository, an image's floor, a Steam app, a URL. A channel
      # absent here has no declared source — the name is the whole
      # coordinate (pip, gems, rocks, mods, casks, the addressable ones).
      DECLARED_SOURCE_KEYS = T.let(
        {
          brew: "tap", ruby: "tap", python: "tap",
          cmake: "repo", gh: "repo",
          image: "from",
          steam: "app",
          url: "url", egs: "url",
        }.freeze,
        T::Hash[Symbol, String],
      )

      # @param schemes [Hash{Symbol => VersionScheme}] integration → its
      #   requirement semantics (Registry.schemes), asked whether a locked
      #   version still satisfies its declaration
      sig { params(schemes: T::Hash[Symbol, VersionScheme]).void }
      def initialize(schemes:)
        @schemes = schemes
      end

      # @param pin [Dependency] the lock's pin
      # @param declaration [ScopedDeclaration] the declaration
      # @return [Boolean] whether the pin satisfies the declaration
      sig { params(pin: Dependency, declaration: ScopedDeclaration).returns(T::Boolean) }
      def satisfies?(pin, declaration)
        [
          pin.group == declaration.scope.group,
          pin.metadata.slice("host", "env") == declaration.scope.to_metadata,
          resolved_from?(pin, declaration),
          still_asked?(pin, declaration),
        ].all?
      end

      private

      # Whether the pin was resolved from the source the declaration names,
      # read from the metadata the pin's channel records it under. An image
      # pin records its floor and resolved its tag, so the two together are
      # the declared reference; a channel with no declared source has
      # nothing to compare, and the name's agreement is the identity's.
      #
      # @param pin [Dependency] the lock's pin
      # @param ask [ScopedDeclaration] the declaration
      # @return [Boolean]
      sig { params(pin: Dependency, ask: ScopedDeclaration).returns(T::Boolean) }
      def resolved_from?(pin, ask)
        key = DECLARED_SOURCE_KEYS[pin.integration]
        return true if key.nil?

        declared = pin.metadata[key]
        declared = "#{declared}:#{pin.version}" if pin.integration == Lockfile::IMAGE_INTEGRATION
        declared == ask.source
      end

      # Whether the locked version is what the declaration asks for: the
      # revision it addresses, or a version its requirement admits.
      #
      # @param pin [Dependency] the lock's pin
      # @param ask [ScopedDeclaration] the declaration
      # @return [Boolean]
      sig { params(pin: Dependency, ask: ScopedDeclaration).returns(T::Boolean) }
      def still_asked?(pin, ask)
        revision = ask.revision
        return pin.version == revision if revision

        admitted?(pin, ask)
      end

      # A pin without a version (a cask pins none) and an integration
      # without a scheme both answer an unconstrained ask and no other.
      #
      # @param pin [Dependency] the lock's pin, read as a version of the universe
      # @param ask [ScopedDeclaration]
      # @return [Boolean] whether the ask's requirement admits the locked version
      sig { params(pin: Dependency, ask: ScopedDeclaration).returns(T::Boolean) }
      def admitted?(pin, ask)
        locked = pin.version
        scheme = @schemes[ask.integration]
        return ask.requirement.any? if locked.nil? || scheme.nil?

        scheme.satisfies?(PackageVersion.new(version: locked, metadata: pin.metadata), ask.requirement)
      rescue VersionScheme::InvalidVersionError
        false
      end
    end
  end
end
