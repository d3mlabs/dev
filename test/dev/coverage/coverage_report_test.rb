# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/coverage"
require "pathname"

transform!(RSpock::AST::Transformation)
class Dev::Coverage::CoverageReportTest < Minitest::Test
  REPORT = Dev::Coverage::CoverageReport

  test "hits answers a recorded line, and nil for a line or a file the report has no record of" do
    Given "a report over one file with three coverable lines"
    report = REPORT.new(files: { Pathname("lib/x.rb") => { 1 => 2, 2 => 0, 4 => 1 } })

    Expect "the recorded lines by their hits; the blank line 3 and the unknown file as not coverable"
    report.hits(Pathname("lib/x.rb"), 1) == 2
    report.hits(Pathname("lib/x.rb"), 2) == 0
    report.hits(Pathname("lib/x.rb"), 3).nil?
    report.hits(Pathname("lib/y.rb"), 1).nil?
  end

  test "the line total counts every coverable line across files, and the ones that ran" do
    Given "two files, five coverable lines, three of them run"
    report = REPORT.new(files: {
      Pathname("lib/x.rb") => { 1 => 2, 2 => 0, 4 => 1 },
      Pathname("lib/y.rb") => { 1 => 0, 2 => 7 },
    })

    Expect
    report.line_total == REPORT::LineTotal.new(covered: 3, coverable: 5)
    report.line_total.to_s == "3/5 lines (60.0%)"
  end

  test "an empty report covers nothing: 0/0 at 0.0%, never a full mark over nothing" do
    Expect
    REPORT.new(files: {}).line_total.to_s == "0/0 lines (0.0%)"
  end

  test "value semantics: reports over the same files are one report" do
    Given
    files = { Pathname("lib/x.rb") => { 1 => 1 } }

    Expect
    assert_value_semantics(
      REPORT.new(files:),
      equal_to: REPORT.new(files: { Pathname("lib/x.rb") => { 1 => 1 } }),
      unequal_to: [REPORT.new(files: {})],
    )
    assert_value_semantics(
      REPORT::LineTotal.new(covered: 1, coverable: 2),
      equal_to: REPORT::LineTotal.new(covered: 1, coverable: 2),
      unequal_to: [REPORT::LineTotal.new(covered: 2, coverable: 2)],
    )
  end
end
