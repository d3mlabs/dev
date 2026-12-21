# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/coverage"
require "pathname"

transform!(RSpock::AST::Transformation)
class Dev::Coverage::PatchCoverageTest < Minitest::Test
  COVERAGE = Dev::Coverage::PatchCoverage
  VERDICT = COVERAGE::Verdict
  SCOPE = Dev::Coverage::ReportScope
  TOTAL = Dev::Coverage::CoverageReport::LineTotal

  # @param path [String]
  # @param line [Integer]
  # @param verdict [COVERAGE::Verdict]
  # @param scope [SCOPE, nil]
  # @return [COVERAGE::Judgement]
  def judgement(path, line, verdict, scope = SCOPE.default)
    COVERAGE::Judgement.new(path: Pathname(path), line:, verdict:, scope:)
  end

  test "the verdicts read back by kind, each in patch order, and a judgement spells its location" do
    Given
    covered = judgement("lib/a.rb", 1, VERDICT::Covered)
    uncovered = judgement("lib/a.rb", 2, VERDICT::Uncovered)
    unjudged = judgement("src/b.cpp", 3, VERDICT::Unjudged, nil)
    later = judgement("lib/c.rb", 9, VERDICT::Uncovered)
    coverage = COVERAGE.new(judgements: [covered, uncovered, unjudged, later], totals: [])

    Expect
    coverage.covered == [covered]
    coverage.uncovered == [uncovered, later]
    coverage.unjudged == [unjudged]
    uncovered.location == "lib/a.rb:2"
  end

  test "value semantics: a judgement is its location, verdict and scope; a total its scope and count" do
    Expect
    assert_value_semantics(
      judgement("lib/a.rb", 1, VERDICT::Covered),
      equal_to: judgement("lib/a.rb", 1, VERDICT::Covered),
      unequal_to: [judgement("lib/a.rb", 1, VERDICT::Uncovered), judgement("lib/a.rb", 1, VERDICT::Covered, nil)],
    )
    assert_value_semantics(
      COVERAGE::ReportTotal.new(scope: SCOPE.default, total: TOTAL.new(covered: 1, coverable: 2)),
      equal_to: COVERAGE::ReportTotal.new(scope: SCOPE.default, total: TOTAL.new(covered: 1, coverable: 2)),
      unequal_to: [COVERAGE::ReportTotal.new(scope: SCOPE.default, total: TOTAL.new(covered: 2, coverable: 2))],
    )
    assert_value_semantics(
      COVERAGE.new(judgements: [judgement("lib/a.rb", 1, VERDICT::Covered)], totals: []),
      equal_to: COVERAGE.new(judgements: [judgement("lib/a.rb", 1, VERDICT::Covered)], totals: []),
      unequal_to: [COVERAGE.new(judgements: [], totals: [])],
    )
  end
end
