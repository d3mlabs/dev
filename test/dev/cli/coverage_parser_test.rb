# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/coverage_parser"
require "dev/coverage"
require "dev/lifecycle/file_selection"
require "pathname"

transform!(RSpock::AST::Transformation)
class Dev::Cli::CoverageParserTest < Minitest::Test
  PARSER = Dev::Cli::CoverageParser
  DECLARATION = Dev::Coverage::Declaration
  SCOPE = Dev::Coverage::ReportScope
  SELECTION = Dev::Lifecycle::FileSelection

  test "an absent key is the default: the report dev test writes, over everything" do
    Expect
    PARSER.new.parse(nil) == DECLARATION::DEFAULT
  end

  test "false is no report at all" do
    Expect
    PARSER.new.parse(false) == DECLARATION::NONE
  end

  test "reports: lists each report with the paths it covers, in order; covers: omitted is everything" do
    Given
    raw = {
      "reports" => [
        { "path" => "coverage/lcov.info", "covers" => ["lib/", "test/"] },
        { "path" => "build/coverage/lcov.info" },
      ],
    }

    Expect
    PARSER.new.parse(raw) == DECLARATION.new(scopes: [
      SCOPE.new(report: Pathname("coverage/lcov.info"), selection: SELECTION.parse(["lib/", "test/"])),
      SCOPE.new(report: Pathname("build/coverage/lcov.info"), selection: SELECTION.all),
    ])
  end

  test "a value that is neither false nor a mapping is refused naming the shape: #{kind}" do
    When
    PARSER.new.parse(raw)

    Then
    e = raises PARSER::InvalidCoverageError
    e.message.include?("dev.yml `coverage:` is #{raw.inspect}")
    e.message.include?("`coverage: false`, or `coverage: { reports:")
    e.message.include?("the default, so delete the key") == (raw == true)

    Where
    raw                    | kind
    true                   | "the default, spelled"
    "coverage/lcov.info"   | "a bare path"
    ["coverage/lcov.info"] | "a list"
  end

  test "a key other than reports:, at the top or on a report, is refused by name" do
    When
    PARSER.new.parse(raw)

    Then
    e = raises PARSER::UnknownCoverageKeyError
    e.message.include?(named)

    Where
    raw                                                            | named
    { "reports" => [{ "path" => "a.info" }], "format" => "lcov" }  | "declares `format:`"
    { "reports" => [{ "path" => "a.info", "paths" => ["lib/"] }] } | "entry 1 declares `paths:`"
  end

  test "reports: not a non-empty list, or a report without a relative path or with covers: not a list of patterns, is refused with the fix" do
    When
    PARSER.new.parse(raw)

    Then
    e = raises PARSER::InvalidReportError
    e.message.include?(named)

    Where
    raw                                                           | named
    { "reports" => [] }                                           | "`coverage: reports:` is []"
    { "reports" => "coverage/lcov.info" }                         | "declare `coverage: false` to have none"
    { "reports" => ["coverage/lcov.info"] }                       | "entry 1 is \"coverage/lcov.info\""
    { "reports" => [{ "covers" => ["lib/"] }] }                   | "entry 1 needs `path:`"
    { "reports" => [{ "path" => "" }] }                           | "entry 1 needs `path:`"
    { "reports" => [{ "path" => "/tmp/lcov.info" }] }             | "is absolute"
    { "reports" => [{ "path" => "a.info", "covers" => "lib/" }] } | "`covers:` is \"lib/\""
    { "reports" => [{ "path" => "a.info", "covers" => [1] }] }    | "`covers:` is [1]"
  end

  test "a covers: pattern with nothing to match is the pattern grammar's refusal" do
    When
    PARSER.new.parse({ "reports" => [{ "path" => "a.info", "covers" => ["/"] }] })

    Then
    raises Dev::Lifecycle::FilePattern::InvalidFilePatternError
  end
end
