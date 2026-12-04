# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "dependency"
require_relative "package_version"
require_relative "scoped_declaration"
require_relative "steam_branch"
require_relative "version_scheme"

module Dev
  module Deps
    # Whether a pin the lock records answers a declaration the manifest
    # makes: the same group, the same scope (host, env), the same declared
    # source, and a version the declaration still asks for — the revision
    # it addresses, or one its requirement admits under the integration's
    # scheme.
    #
    # The one place a pin is read against a declaration: the install guard
    # asks it whether the lock still answers the manifest
    # (LockfileService#drift). The answer is never recorded: conformance is
    # computed from the two, never stored in either.
    class PinService
      extend T::Sig

      # Per channel, the source its declaration named (PackageId#source),
      # read back from what the pin records: brew's tap, a git or GitHub
      # repository, a URL — one metadata key; an image's floor at its tag
      # and a Steam app on its branch — composed from two. A channel absent
      # here has no declared source — the name is the whole coordinate
      # (pip, gems, rocks, mods, casks, the addressable ones).
      DECLARED_SOURCES = T.let(
        {
          brew: ->(pin) { pin.metadata["tap"] },
          ruby: ->(pin) { pin.metadata["tap"] },
          python: ->(pin) { pin.metadata["tap"] },
          cmake: ->(pin) { pin.metadata["repo"] },
          gh: ->(pin) { pin.metadata["repo"] },
          image: ->(pin) { "#{pin.metadata["from"]}:#{pin.version}" },
          steam: ->(pin) { SteamBranch.new(app: pin.metadata["app"].to_s, branch: pin.metadata["branch"].to_s).to_s },
          url: ->(pin) { pin.metadata["url"] },
          egs: ->(pin) { pin.metadata["url"] },
        }.freeze,
        T::Hash[Symbol, T.proc.params(pin: Dependency).returns(T.nilable(String))],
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
      # read back from what the pin's channel records (DECLARED_SOURCES). A
      # channel with no declared source has nothing to compare, and the
      # name's agreement is the identity's.
      #
      # @param pin [Dependency] the lock's pin
      # @param ask [ScopedDeclaration] the declaration
      # @return [Boolean]
      sig { params(pin: Dependency, ask: ScopedDeclaration).returns(T::Boolean) }
      def resolved_from?(pin, ask)
        declared = DECLARED_SOURCES[pin.integration]
        return true if declared.nil?

        declared.call(pin) == ask.source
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
