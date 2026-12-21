# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "coverage_report"
require_relative "declaration"
require_relative "lcov_reader"
require_relative "patch"
require_relative "patch_coverage"
require_relative "report_scope"

module Dev
  module Coverage
    # The gate: a patch judged against the declared report scopes. Each
    # changed line goes to the first scope covering its path, and that
    # scope's report decides — hits, no hits, or no record, which is no
    # verdict — or the line is unjudged: no scope covers it, or the scope's
    # report is not on disk. Every report on disk is read, for its total.
    # None on disk is the one refusal: there is nothing to judge against,
    # and `dev test` is what writes one.
    class Gate
      extend T::Sig

      # No declared report exists on disk.
      class NoReportError < RuntimeError; end

      # scope → its report, nil when the file is not on disk
      Reports = T.type_alias { T::Hash[ReportScope, T.nilable(CoverageReport)] }

      # @param root [Pathname] the repository root: where the reports are
      #   and what their paths are relative to
      # @param reader [LcovReader] reads a report
      sig { params(root: Pathname, reader: LcovReader).void }
      def initialize(root:, reader: LcovReader.new)
        @root = root
        @reader = reader
      end

      # @param patch [Patch]
      # @param declaration [Declaration] the scopes, in match order
      # @return [PatchCoverage]
      # @raise [NoReportError] when no scope's report is on disk
      # @raise [LcovReader::RecordOutsideRootError, LcovReader::MalformedReportError]
      sig { params(patch: Patch, declaration: Declaration).returns(PatchCoverage) }
      def judge(patch:, declaration:)
        reports = read_reports(declaration)
        if reports.values.none?
          raise NoReportError,
            "no coverage report at #{reports.keys.map(&:report).join(", ")} — run `dev test` first"
        end

        judgements = patch.locations.filter_map { |path, line| judge_line(path, line, declaration, reports) }
        totals = reports.filter_map do |scope, report|
          PatchCoverage::ReportTotal.new(scope:, total: report.line_total) if report
        end
        PatchCoverage.new(judgements:, totals:)
      end

      private

      # @param declaration [Declaration]
      # @return [Hash{ReportScope => CoverageReport, nil}] every scope, its
      #   report read when on disk
      sig { params(declaration: Declaration).returns(Reports) }
      def read_reports(declaration)
        declaration.scopes.to_h do |scope|
          path = @root + scope.report
          [scope, path.file? ? @reader.read(path, root: @root) : nil]
        end
      end

      # @param path [Pathname] relative to the root
      # @param line [Integer]
      # @param declaration [Declaration]
      # @param reports [Hash{ReportScope => CoverageReport, nil}]
      # @return [PatchCoverage::Judgement, nil] nil for a line no report covers
      sig do
        params(path: Pathname, line: Integer, declaration: Declaration, reports: Reports)
          .returns(T.nilable(PatchCoverage::Judgement))
      end
      def judge_line(path, line, declaration, reports)
        scope = declaration.scopes.find { |candidate| candidate.covers?(path) }
        return judgement(path, line, PatchCoverage::Verdict::Unjudged, nil) if scope.nil?

        report = reports.fetch(scope)
        return judgement(path, line, PatchCoverage::Verdict::Unjudged, scope) if report.nil?

        hits = report.hits(path, line)
        return nil if hits.nil?

        judgement(path, line, hits.zero? ? PatchCoverage::Verdict::Uncovered : PatchCoverage::Verdict::Covered, scope)
      end

      # @param path [Pathname]
      # @param line [Integer]
      # @param verdict [PatchCoverage::Verdict]
      # @param scope [ReportScope, nil]
      # @return [PatchCoverage::Judgement]
      sig do
        params(path: Pathname, line: Integer, verdict: PatchCoverage::Verdict, scope: T.nilable(ReportScope))
          .returns(PatchCoverage::Judgement)
      end
      def judgement(path, line, verdict, scope)
        PatchCoverage::Judgement.new(path:, line:, verdict:, scope:)
      end
    end
  end
end
