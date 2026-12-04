# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"

module Dev
  module Deps
    # The identity of a package in dev's domain: which integration's
    # universe it lives in, and its name there. Nothing else — not where
    # the universe is read from (PackageAddress#source), not a version.
    #
    # It is the key everything pairs on: the lock nests pins under it
    # (`integration:` → `name:`), a merge replaces a pin by it, drift pairs
    # a declaration with its pin by it, the Resolver resolves each identity
    # once and refuses disagreeing asks for one (ConflictingDeclarationError).
    # The integration is part of it because two ecosystems can each publish
    # an "ffi", and keying on the bare name would silently collapse them.
    #
    # Declarations and pins both answer `id` (ScopedDeclaration#id,
    # Dependency#id); the same value from either side is the same package.
    class PackageId
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [Symbol] the integration whose universe this package lives in
      sig { returns(Symbol) }
      attr_reader :integration

      # @return [String] the package's name within that universe
      sig { returns(String) }
      attr_reader :name

      # @param integration [Symbol] :bundler, :ficsit, :cmake, …
      # @param name [String] the package's name within that integration
      sig { params(integration: Symbol, name: String).void }
      def initialize(integration:, name:)
        @integration = integration
        @name = name
        freeze
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [integration, name]
      end

      # @return [String] "integration/name"
      sig { returns(String) }
      def to_s
        "#{integration}/#{name}"
      end
    end
  end
end
