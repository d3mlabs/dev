# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"
require_relative "package_id"

module Dev
  module Deps
    # Where a package is read from: its identity (PackageId — integration
    # and name) at the source coordinate its declaration named, where the
    # channel has one — a brew tap, a git or GitHub repository, an image's
    # floor, a Steam app on its branch. Registry-backed channels have none:
    # the name alone is the address.
    #
    # This is what crosses the repository seam: `find(address)` reports the
    # package there, `address_of(pin)` reads the address back from a pin
    # find minted. The identity inside it is what the lock, the merge and
    # the Resolver key on (`id`); the coordinate is not part of identity —
    # one package declared at two coordinates is a conflict the Resolver
    # refuses, never two packages.
    #
    # A plain value class rather than Data.define: `source` carries a default,
    # and Data.define with a keyword-args initialize override is rejected by
    # Sorbet at `typed: strict` (error 4010).
    #
    # See docs/deps-architecture.md for the ontology this belongs to.
    class PackageAddress
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [Symbol] the integration whose universe this package lives in
      sig { returns(Symbol) }
      attr_reader :integration

      # @return [String] the package's name within that universe
      sig { returns(String) }
      attr_reader :name

      # @return [String, nil] source coordinates for source-based packages
      sig { returns(T.nilable(String)) }
      attr_reader :source

      # @param integration [Symbol] :bundler, :ficsit, :cmake, …
      # @param name [String] the package's name within that integration
      # @param source [String, nil] source coordinates for source-based
      #   packages (a git repo URL); nil for registry-backed types, where the
      #   name alone identifies the package
      sig { params(integration: Symbol, name: String, source: T.nilable(String)).void }
      def initialize(integration:, name:, source: nil)
        @integration = integration
        @name = name
        @source = source
        freeze
      end

      # @return [PackageId] the package this address reads
      sig { returns(PackageId) }
      def id
        PackageId.new(integration:, name:)
      end

      # @return [Array] the members that constitute the address
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [integration, name, source]
      end

      # @return [String] "integration/name", with the source appended when the
      #   package is source-based
      sig { returns(String) }
      def to_s
        source ? "#{integration}/#{name} (#{source})" : "#{integration}/#{name}"
      end
    end
  end
end
