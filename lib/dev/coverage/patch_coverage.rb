# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../value_equality"
require_relative "coverage_report"
require_relative "report_scope"

module Dev
  module Coverage
    # The verdict over a patch: each added or changed line a report speaks
    # for, judged by its hits — covered, uncovered — or unjudged, when no
    # scope covers its path or the scope's report is not on disk; and each
    # report's line total. A line no report can cover (a blank, a skip, a
    # file the producer never instrumented) has no verdict and is not
    # here: the producer decided it is not coverable, and the gate never
    # second-guesses the producer.
    class PatchCoverage
      extend T::Sig
      include Dev::ValueEquality::Derived

      # What the gate says about one line.
      class Verdict < T::Enum
        enums do
          # Ran at least once under the scope's report.
          Covered = new
          # In the scope's report, with zero hits.
          Uncovered = new
          # No scope covers the path, or the scope's report is missing.
          Unjudged = new
        end
      end

      # One line's verdict, with the scope that gave it: nil when no scope
      # covers the path (the one unjudged case with no report to name).
      class Judgement < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :path, Pathname
        const :line, Integer
        const :verdict, Verdict
        const :scope, T.nilable(ReportScope)

        # @return [String] "lib/dev/coverage/gate.rb:41"
        sig { returns(String) }
        def location
          "#{path}:#{line}"
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [path, line, verdict, scope]
        end
      end

      # One report's line total, under the scope it was read for.
      class ReportTotal < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :scope, ReportScope
        const :total, CoverageReport::LineTotal

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [scope, total]
        end
      end

      # @return [Array<Judgement>] in patch order
      sig { returns(T::Array[Judgement]) }
      attr_reader :judgements

      # @return [Array<ReportTotal>] one per report read, in scope order
      sig { returns(T::Array[ReportTotal]) }
      attr_reader :totals

      # @param judgements [Array<Judgement>]
      # @param totals [Array<ReportTotal>]
      sig { params(judgements: T::Array[Judgement], totals: T::Array[ReportTotal]).void }
      def initialize(judgements:, totals:)
        @judgements = judgements
        @totals = totals
      end

      # @return [Array<Judgement>]
      sig { returns(T::Array[Judgement]) }
      def covered
        with(Verdict::Covered)
      end

      # @return [Array<Judgement>]
      sig { returns(T::Array[Judgement]) }
      def uncovered
        with(Verdict::Uncovered)
      end

      # @return [Array<Judgement>]
      sig { returns(T::Array[Judgement]) }
      def unjudged
        with(Verdict::Unjudged)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [judgements, totals]
      end

      private

      # @param verdict [Verdict]
      # @return [Array<Judgement>] the judgements with it, in patch order
      sig { params(verdict: Verdict).returns(T::Array[Judgement]) }
      def with(verdict)
        @judgements.select { |judgement| judgement.verdict == verdict }
      end
    end
  end
end
