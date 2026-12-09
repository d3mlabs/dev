# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "dependency"
require_relative "package_version"
require_relative "repository"
require_relative "scoped_declaration"
require_relative "version_scheme"

module Dev
  module Deps
    # Whether a pin the lock records answers a declaration the manifest
    # makes: the same package, the same scope, and a version the declaration
    # still asks for — the revision it addresses, or one its requirement
    # admits under the integration's scheme.
    #
    # Each comparison is asked of the value that owns it: the package is the
    # pin's repository's reading of the pin (Repository#address_of, the
    # inverse of the find that minted it) against the declaration's address
    # — the same identity at the same coordinate; the scope is
    # Dependency#scope against the declaration's; the version is the
    # scheme's. Nothing per channel lives here.
    #
    # The one place a pin is read against a declaration: the install guard
    # asks it whether the lock still answers the manifest
    # (LockfileService#drift). The answer is never recorded: conformance is
    # computed from the two, never stored in either.
    class PinService
      extend T::Sig

      # @param repositories [Hash{Symbol => Repository}] integration → the
      #   repository that minted its pins (Registry.repositories), asked
      #   which package a pin is
      # @param schemes [Hash{Symbol => VersionScheme}] integration → its
      #   requirement semantics (Registry.schemes), asked whether a locked
      #   version still satisfies its declaration
      sig { params(repositories: T::Hash[Symbol, Repository], schemes: T::Hash[Symbol, VersionScheme]).void }
      def initialize(repositories:, schemes:)
        @repositories = repositories
        @schemes = schemes
      end

      # @param pin [Dependency] the lock's pin
      # @param declaration [ScopedDeclaration] the declaration
      # @return [Boolean] whether the pin satisfies the declaration
      sig { params(pin: Dependency, declaration: ScopedDeclaration).returns(T::Boolean) }
      def satisfies?(pin, declaration)
        [
          @repositories.fetch(pin.integration).address_of(pin) == declaration.address,
          pin.scope == declaration.scope.universal,
          held_for?(pin, declaration),
          still_asked?(pin, declaration),
        ].all?
      end

      private

      # Whether the pin is held where the row is written: a universal pin
      # answers every row (another row may have made it universal), a held
      # pin answers a row in one of its environments and never a universal
      # row. The pin's environments are the union over its rows
      # (Resolver#stamp_environments), so the row's one is looked up in it.
      #
      # @param pin [Dependency] the lock's pin
      # @param ask [ScopedDeclaration] the declaration
      # @return [Boolean]
      sig { params(pin: Dependency, ask: ScopedDeclaration).returns(T::Boolean) }
      def held_for?(pin, ask)
        environment = ask.scope.environment
        return pin.environments.nil? if environment.nil?

        pin.held_in?(environment)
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
