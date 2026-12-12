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
    #
    # Where a pin names another package — the lock's `admitted_by` — the
    # identity is written `<integration>:<name>` and read back by `parse`.
    class PackageId
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A spelling that is not `<integration>:<name>`.
      class MalformedIdError < ArgumentError; end

      # What separates the integration from the name; a name may carry it.
      SEPARATOR = ":"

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

      # @return [String] `<integration>:<name>`
      sig { returns(String) }
      def to_s
        "#{integration}#{SEPARATOR}#{name}"
      end

      class << self
        extend T::Sig

        # @param text [String] `<integration>:<name>`, as {#to_s} writes it
        # @return [PackageId]
        # @raise [MalformedIdError] without an integration or a name
        sig { params(text: String).returns(PackageId) }
        def parse(text)
          integration, name = text.split(SEPARATOR, 2)
          if integration.nil? || integration.empty? || name.nil? || name.empty?
            raise MalformedIdError, "#{text.inspect} is not a package identity: expected <integration>#{SEPARATOR}<name>"
          end

          new(integration: integration.to_sym, name:)
        end
      end
    end
  end
end
