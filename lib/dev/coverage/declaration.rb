# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"
require_relative "report_scope"

module Dev
  module Coverage
    # What dev.yml's `coverage:` declares: the report scopes the gate judges
    # a patch by, in the order they are tried. One report over everything
    # when the key is absent (DEFAULT); the `reports:` listed, for a repo
    # with several suites; or none at all (`coverage: false`, NONE), which
    # `dev coverage` answers with a note and exit 0 — a repo that measures
    # nothing, said so, rather than one whose report is missing.
    class Declaration
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [Array<ReportScope>] in the order a changed file is matched
      sig { returns(T::Array[ReportScope]) }
      attr_reader :scopes

      # @param scopes [Array<ReportScope>]
      sig { params(scopes: T::Array[ReportScope]).void }
      def initialize(scopes:)
        @scopes = scopes
      end

      # Whether the project declared it has no coverage report.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def none?
        @scopes.empty?
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [scopes]
      end

      # A repo that says nothing: the report `dev test` writes, over everything.
      DEFAULT = T.let(new(scopes: [ReportScope.default]).freeze, Declaration)
      # `coverage: false`.
      NONE = T.let(new(scopes: []).freeze, Declaration)
    end
  end
end
