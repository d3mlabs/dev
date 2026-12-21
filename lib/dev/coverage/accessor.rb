# typed: strict
# frozen_string_literal: true

require "stringio"
require "dev/actions_job_context"
require_relative "declaration"
require_relative "diff_base"
require_relative "gate"
require_relative "git_patch"
require_relative "patch"
require_relative "patch_coverage"

module Dev
  module Coverage
    # `dev coverage`: the patch read from git, judged by the gate, reported
    # on the stream and the verdict raised. Each uncovered line prints as
    # `path:line`, bare, first; the unjudged follow under a heading per
    # cause; then one summary line; last, each report's line total. Any
    # uncovered line is the failure. An unjudged line is one in a job —
    # a missing report or a missing scope is never a pass there — and a
    # note at a terminal, where the suite that writes the report may not
    # have run yet. In a GitHub Actions job each listed line also goes out
    # as a workflow command (`::error file=…,line=…::…`), which GitHub
    # renders on the pull request's diff.
    class Accessor
      extend T::Sig

      # An added or changed line ran under no test.
      class UncoveredLinesError < RuntimeError; end

      # In a job: an added or changed line no report judged.
      class UnjudgedLinesError < RuntimeError; end

      NO_SCOPE_REASON = "no coverage report covers this path"
      NO_SCOPE_HEADING = "no coverage report covers these paths: declare one under `coverage: reports:` in dev.yml"

      # @param declaration [Declaration] the project's report scopes
      # @param gate [Gate] over the project root
      # @param patches [GitPatch] over the project's git
      # @param out [IO, StringIO] where the report goes
      # @param inside_job [Boolean] whether this is a GitHub Actions job
      sig do
        params(declaration: Declaration, gate: Gate, patches: GitPatch, out: T.any(IO, StringIO), inside_job: T::Boolean).void
      end
      def initialize(declaration:, gate:, patches:, out: $stdout, inside_job: ActionsJobContext.inside?)
        @declaration = declaration
        @gate = gate
        @patches = patches
        @out = out
        @inside_job = inside_job
      end

      # Judge the working tree's patch and report it.
      #
      # @param base [String, nil] the ref to judge against; nil for the
      #   default (GitPatch#default_base)
      # @return [void]
      # @raise [UncoveredLinesError] an uncovered line
      # @raise [UnjudgedLinesError] in a job, an unjudged line and none uncovered
      # @raise [GitPatch::NoDefaultBaseError, GitPatch::BaseNotFoundError, Gate::NoReportError]
      sig { params(base: T.nilable(String)).void }
      def check(base: nil)
        if @declaration.none?
          @out.puts "dev coverage: dev.yml declares `coverage: false` — no report to judge the patch by"
          return
        end

        diff_base = @patches.base(base || @patches.default_base)
        patch = @patches.read(diff_base)
        coverage = @gate.judge(patch:, declaration: @declaration)
        report(coverage, patch:, diff_base:)
        verdict!(coverage)
      end

      private

      # @param coverage [PatchCoverage]
      # @param patch [Patch]
      # @param diff_base [DiffBase]
      # @return [void]
      sig { params(coverage: PatchCoverage, patch: Patch, diff_base: DiffBase).void }
      def report(coverage, patch:, diff_base:)
        coverage.uncovered.each { |judgement| print_line(judgement, "uncovered") }
        coverage.unjudged.group_by(&:scope).each do |scope, judgements|
          @out.puts "#{heading(scope)}#{" (exit 1 in CI)" unless @inside_job}:"
          judgements.each { |judgement| print_line(judgement, "unjudged (#{reason(scope)})") }
        end
        @out.puts summary(coverage, patch:, diff_base:)
        coverage.totals.each { |total| @out.puts "#{total.scope.report}: #{total.total}" }
        # The verdict the CLI boundary prints on stderr follows the list it
        # refers to, through a pipe as at a terminal.
        @out.flush
      end

      # @param scope [ReportScope, nil] the scope the lines fell under; nil for none
      # @return [String] why they are unjudged, as the annotation says it
      sig { params(scope: T.nilable(ReportScope)).returns(String) }
      def reason(scope)
        scope ? "#{scope.report} is missing" : NO_SCOPE_REASON
      end

      # @param scope [ReportScope, nil] the scope the lines fell under; nil for none
      # @return [String] the heading over them, with the remedy
      sig { params(scope: T.nilable(ReportScope)).returns(String) }
      def heading(scope)
        return "unjudged — #{scope.report} is missing: run the suite that writes it" if scope

        "unjudged — #{NO_SCOPE_HEADING}"
      end

      # One line's location, and in a job its annotation.
      #
      # @param judgement [PatchCoverage::Judgement]
      # @param message [String] what the annotation says
      # @return [void]
      sig { params(judgement: PatchCoverage::Judgement, message: String).void }
      def print_line(judgement, message)
        @out.puts judgement.location
        @out.puts "::error file=#{judgement.path},line=#{judgement.line}::#{message}" if @inside_job
      end

      # @param coverage [PatchCoverage]
      # @param patch [Patch]
      # @param diff_base [DiffBase]
      # @return [String] the counts, which add up to the patch
      sig { params(coverage: PatchCoverage, patch: Patch, diff_base: DiffBase).returns(String) }
      def summary(coverage, patch:, diff_base:)
        not_coverable = patch.size - coverage.judgements.size
        "dev coverage: #{count(patch.size, "line")} added or changed against #{diff_base}: " \
          "#{coverage.covered.size} covered, #{coverage.uncovered.size} uncovered, " \
          "#{coverage.unjudged.size} unjudged, #{not_coverable} not coverable"
      end

      # @param coverage [PatchCoverage]
      # @return [void]
      # @raise [UncoveredLinesError]
      # @raise [UnjudgedLinesError]
      sig { params(coverage: PatchCoverage).void }
      def verdict!(coverage)
        uncovered = coverage.uncovered.size
        unjudged = coverage.unjudged.size
        if uncovered.positive?
          raise UncoveredLinesError,
            "#{count(uncovered, "added or changed line")} ran under no test (listed above as path:line)"
        end
        return unless unjudged.positive? && @inside_job

        raise UnjudgedLinesError,
          "#{count(unjudged, "added or changed line")} under no coverage report (listed above as path:line)"
      end

      # @param number [Integer]
      # @param noun [String] singular
      # @return [String] "1 line", "2 lines"
      sig { params(number: Integer, noun: String).returns(String) }
      def count(number, noun)
        "#{number} #{noun}#{"s" unless number == 1}"
      end
    end
  end
end
