# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/coverage"
require "dev/lifecycle/file_selection"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Coverage::GateTest < Minitest::Test
  GATE = Dev::Coverage::Gate
  PATCH = Dev::Coverage::Patch
  SCOPE = Dev::Coverage::ReportScope
  DECLARATION = Dev::Coverage::Declaration
  COVERAGE = Dev::Coverage::PatchCoverage
  VERDICT = COVERAGE::Verdict
  TOTAL = Dev::Coverage::CoverageReport::LineTotal
  SELECTION = Dev::Lifecycle::FileSelection

  # @param root [Pathname]
  # @param relative [String] the report's path under the root
  # @param text [String] the tracefile
  # @return [void]
  def write_report(root, relative, text)
    path = root / relative
    path.dirname.mkpath
    path.write(text)
  end

  # @param path [String]
  # @param line [Integer]
  # @param verdict [VERDICT]
  # @param scope [SCOPE, nil]
  # @return [COVERAGE::Judgement]
  def judgement(path, line, verdict, scope)
    COVERAGE::Judgement.new(path: Pathname(path), line:, verdict:, scope:)
  end

  test "under the default scope each changed line is covered or uncovered by its hits; a line or file with no record has no verdict" do
    Given "the default report: x.rb with lines 1 and 2 coverable, and a patch over x.rb's 1, 2, 3 and a test file"
    root = Pathname(Dir.mktmpdir("gate-"))
    write_report(root, "coverage/lcov.info", "SF:./lib/x.rb\nDA:1,4\nDA:2,0\nend_of_record\n")
    patch = PATCH.new(lines: { Pathname("lib/x.rb") => [1, 2, 3], Pathname("test/x_test.rb") => [7] })

    When
    coverage = GATE.new(root:).judge(patch:, declaration: DECLARATION::DEFAULT)

    Then "line 1 covered, line 2 uncovered, line 3 and the test file not coverable; the report's total"
    coverage == COVERAGE.new(
      judgements: [
        judgement("lib/x.rb", 1, VERDICT::Covered, SCOPE.default),
        judgement("lib/x.rb", 2, VERDICT::Uncovered, SCOPE.default),
      ],
      totals: [COVERAGE::ReportTotal.new(scope: SCOPE.default, total: TOTAL.new(covered: 1, coverable: 2))],
    )

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "with several scopes a line goes to the first covering its path; under none it is unjudged, and so is one under a scope whose report is missing" do
    Given "a Ruby report present, a C++ report missing, and a patch touching both and a path neither covers"
    root = Pathname(Dir.mktmpdir("gate-"))
    write_report(root, "coverage/lcov.info", "SF:./lib/x.rb\nDA:1,1\nend_of_record\n")
    ruby = SCOPE.new(report: Pathname("coverage/lcov.info"), selection: SELECTION.parse(["lib/"]))
    cpp = SCOPE.new(report: Pathname("build/lcov.info"), selection: SELECTION.parse(["src/"]))
    declaration = DECLARATION.new(scopes: [ruby, cpp])
    patch = PATCH.new(lines: {
      Pathname("lib/x.rb") => [1],
      Pathname("src/main.cpp") => [10],
      Pathname("docs/readme.md") => [3],
    })

    When
    coverage = GATE.new(root:).judge(patch:, declaration:)

    Then "the Ruby line judged, the C++ line unjudged under its scope, the doc line unjudged under none; one total"
    coverage.judgements == [
      judgement("lib/x.rb", 1, VERDICT::Covered, ruby),
      judgement("src/main.cpp", 10, VERDICT::Unjudged, cpp),
      judgement("docs/readme.md", 3, VERDICT::Unjudged, nil),
    ]
    coverage.totals == [COVERAGE::ReportTotal.new(scope: ruby, total: TOTAL.new(covered: 1, coverable: 1))]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "no declared report on disk is the one refusal, naming the paths and dev test" do
    Given "a root with no report"
    root = Pathname(Dir.mktmpdir("gate-"))

    When
    GATE.new(root:).judge(patch: PATCH.new(lines: { Pathname("lib/x.rb") => [1] }), declaration: DECLARATION::DEFAULT)

    Then
    e = raises GATE::NoReportError
    e.message == "no coverage report at coverage/lcov.info — run `dev test` first"

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "an empty patch against a present report is an empty verdict with the total" do
    Given
    root = Pathname(Dir.mktmpdir("gate-"))
    write_report(root, "coverage/lcov.info", "SF:./lib/x.rb\nDA:1,1\nend_of_record\n")

    Expect
    GATE.new(root:).judge(patch: PATCH.new(lines: {}), declaration: DECLARATION::DEFAULT) == COVERAGE.new(
      judgements: [],
      totals: [COVERAGE::ReportTotal.new(scope: SCOPE.default, total: TOTAL.new(covered: 1, coverable: 1))],
    )

    Cleanup
    FileUtils.rm_rf(root)
  end
end
