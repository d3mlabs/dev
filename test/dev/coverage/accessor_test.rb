# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/coverage"
require "dev/lifecycle/file_selection"
require "pathname"
require "stringio"

transform!(RSpock::AST::Transformation)
class Dev::Coverage::AccessorTest < Minitest::Test
  include SorbetHelper

  ACCESSOR = Dev::Coverage::Accessor
  PATCH = Dev::Coverage::Patch
  SCOPE = Dev::Coverage::ReportScope
  DECLARATION = Dev::Coverage::Declaration
  COVERAGE = Dev::Coverage::PatchCoverage
  VERDICT = COVERAGE::Verdict
  TOTAL = Dev::Coverage::CoverageReport::LineTotal
  DIFF_BASE = Dev::Coverage::DiffBase

  BASE = DIFF_BASE.new(ref: "origin/main", commit: "1234567890abcdef1234567890abcdef12345678", merge_base: true)
  CPP = SCOPE.new(report: Pathname("build/lcov.info"), selection: Dev::Lifecycle::FileSelection.parse(["src/"]))
  # Five lines added or changed: one covered, one uncovered, two unjudged
  # (one under no scope, one under the C++ scope), one not coverable.
  PATCH_OF_FIVE = PATCH.new(lines: { Pathname("lib/x.rb") => [1, 2, 3], Pathname("docs/a.md") => [4], Pathname("src/m.cpp") => [5] })
  TOTALS = [COVERAGE::ReportTotal.new(scope: SCOPE.default, total: TOTAL.new(covered: 17_139, coverable: 29_840))].freeze

  # @param path [String]
  # @param line [Integer]
  # @param verdict [VERDICT]
  # @param scope [SCOPE, nil]
  # @return [COVERAGE::Judgement]
  def judgement(path, line, verdict, scope = SCOPE.default)
    COVERAGE::Judgement.new(path: Pathname(path), line:, verdict:, scope:)
  end

  # The gate and the patch source scripted: the base resolves to BASE, the
  # patch is +patch+, the verdict +coverage+.
  #
  # @return [Array(ACCESSOR, StringIO)] the accessor and its stream
  def accessor_over(patch:, coverage:, declaration: DECLARATION::DEFAULT, inside_job: false, diff_base: BASE)
    out = StringIO.new
    gate = typed_mock(Dev::Coverage::Gate)
    patches = typed_mock(Dev::Coverage::GitPatch)
    patches.stubs(:default_base).returns("origin/main")
    patches.stubs(:base).with(diff_base.ref).returns(diff_base)
    patches.stubs(:read).with(diff_base).returns(patch)
    gate.stubs(:judge).with(patch:, declaration:).returns(coverage)
    [ACCESSOR.new(declaration:, gate:, patches:, out:, inside_job:), out]
  end

  test "every line covered: the summary and the total, exit 0" do
    Given
    coverage = COVERAGE.new(judgements: [judgement("lib/x.rb", 1, VERDICT::Covered), judgement("lib/x.rb", 2, VERDICT::Covered)], totals: TOTALS)
    accessor, out = accessor_over(patch: PATCH.new(lines: { Pathname("lib/x.rb") => [1, 2, 3] }), coverage:)

    When
    accessor.check

    Then "no location, the counts adding up to the patch, the total last"
    out.string == <<~OUT
      dev coverage: 3 lines added or changed against origin/main (merge-base 1234567890ab): 2 covered, 0 uncovered, 0 unjudged, 1 not coverable
      coverage/lcov.info: 17139/29840 lines (57.4%)
    OUT
  end

  test "at a terminal: uncovered lines first as path:line, the unjudged under a heading per cause with the CI note, then the summary and the total; the uncovered line is the failure" do
    Given
    coverage = COVERAGE.new(
      judgements: [
        judgement("lib/x.rb", 1, VERDICT::Covered),
        judgement("lib/x.rb", 2, VERDICT::Uncovered),
        judgement("docs/a.md", 4, VERDICT::Unjudged, nil),
        judgement("src/m.cpp", 5, VERDICT::Unjudged, CPP),
      ],
      totals: TOTALS,
    )
    accessor, out = accessor_over(patch: PATCH_OF_FIVE, coverage:)

    When
    accessor.check

    Then
    e = raises ACCESSOR::UncoveredLinesError
    e.message == "1 added or changed line ran under no test (listed above as path:line)"
    out.string == <<~OUT
      lib/x.rb:2
      unjudged — no coverage report covers these paths: declare one under `coverage: reports:` in dev.yml (exit 1 in CI):
      docs/a.md:4
      unjudged — build/lcov.info is missing: run the suite that writes it (exit 1 in CI):
      src/m.cpp:5
      dev coverage: 5 lines added or changed against origin/main (merge-base 1234567890ab): 1 covered, 1 uncovered, 2 unjudged, 1 not coverable
      coverage/lcov.info: 17139/29840 lines (57.4%)
    OUT
  end

  test "in a job: each listed line also goes out as a workflow command, and the unjudged ones fail too" do
    Given
    coverage = COVERAGE.new(
      judgements: [
        judgement("lib/x.rb", 2, VERDICT::Uncovered),
        judgement("docs/a.md", 4, VERDICT::Unjudged, nil),
        judgement("src/m.cpp", 5, VERDICT::Unjudged, CPP),
      ],
      totals: TOTALS,
    )
    accessor, out = accessor_over(patch: PATCH_OF_FIVE, coverage:, inside_job: true)

    When
    accessor.check

    Then "the uncovered line is the failure named; every line annotated"
    e = raises ACCESSOR::UncoveredLinesError
    e.message.start_with?("1 added or changed line ran under no test")
    out.string == <<~OUT
      lib/x.rb:2
      ::error file=lib/x.rb,line=2::uncovered
      unjudged — no coverage report covers these paths: declare one under `coverage: reports:` in dev.yml:
      docs/a.md:4
      ::error file=docs/a.md,line=4::unjudged (no coverage report covers this path)
      unjudged — build/lcov.info is missing: run the suite that writes it:
      src/m.cpp:5
      ::error file=src/m.cpp,line=5::unjudged (build/lcov.info is missing)
      dev coverage: 5 lines added or changed against origin/main (merge-base 1234567890ab): 0 covered, 1 uncovered, 2 unjudged, 2 not coverable
      coverage/lcov.info: 17139/29840 lines (57.4%)
    OUT
  end

  test "an unjudged line with none uncovered: a note at a terminal, a failure in a job — in_job #{inside_job}" do
    Given
    coverage = COVERAGE.new(judgements: [judgement("docs/a.md", 4, VERDICT::Unjudged, nil)], totals: TOTALS)
    accessor, out = accessor_over(patch: PATCH.new(lines: { Pathname("docs/a.md") => [4] }), coverage:, inside_job:)

    When
    failure = begin
      accessor.check
      nil
    rescue ACCESSOR::UnjudgedLinesError => e
      e
    end

    Then
    (failure&.message == "1 added or changed line under no coverage report (listed above as path:line)") == fails
    out.string.lines.first == "unjudged — no coverage report covers these paths: declare one under `coverage: reports:` in dev.yml#{note}:\n"

    Where
    inside_job | fails | note
    false      | false | " (exit 1 in CI)"
    true       | true  | ""
  end

  test "--base names the ref the patch is judged against, and the summary says which start it resolved to" do
    Given "a release branch with no merge-base in the history"
    release = DIFF_BASE.new(ref: "origin/release", commit: "f" * 40, merge_base: false)
    accessor, out = accessor_over(patch: PATCH.new(lines: {}), coverage: COVERAGE.new(judgements: [], totals: TOTALS), diff_base: release)

    When
    accessor.check(base: "origin/release")

    Then
    out.string.lines.first ==
      "dev coverage: 0 lines added or changed against origin/release (its tree: no merge-base with HEAD in this history): " \
        "0 covered, 0 uncovered, 0 unjudged, 0 not coverable\n"
  end

  test "coverage: false is a note and exit 0: nothing is read" do
    Given
    out = StringIO.new
    accessor = ACCESSOR.new(declaration: DECLARATION::NONE, gate: typed_mock(Dev::Coverage::Gate), patches: typed_mock(Dev::Coverage::GitPatch), out:)

    When
    accessor.check

    Then
    out.string == "dev coverage: dev.yml declares `coverage: false` — no report to judge the patch by\n"
  end
end
