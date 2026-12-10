# typed: strict
# frozen_string_literal: true

require_relative "declaration"
require_relative "package_version"
require_relative "../value_equality"

module Dev
  module Deps
    # One edge of a Published claim: the ask a version's published
    # declared-deps make of a package, and — where the upstream's record
    # carries the pin it locked (source, integrity, the integration's
    # facts) — the version the Resolver mints the pin from without asking
    # the package's universe. A universe is today's offer; a carried pin
    # is what the upstream built against, which the universe may no longer
    # hold (a brew formula moved on). An edge carrying nothing resolves
    # against the universe as any declaration does.
    class Edge
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [Declaration] the ask: the package at its address, at
      #   exactly the version the upstream locked
      sig { returns(Declaration) }
      attr_reader :declaration

      # @return [PackageVersion, nil] the version to mint from, when carried
      sig { returns(T.nilable(PackageVersion)) }
      attr_reader :carried

      # @param declaration [Declaration]
      # @param carried [PackageVersion, nil]
      sig { params(declaration: Declaration, carried: T.nilable(PackageVersion)).void }
      def initialize(declaration:, carried: nil)
        @declaration = declaration
        @carried = carried
        freeze
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [declaration, carried]
      end
    end
  end
end
