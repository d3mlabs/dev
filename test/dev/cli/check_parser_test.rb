# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "dev/cli/check_parser"
require "yaml"

transform!(RSpock::AST::Transformation)
class Dev::Cli::CheckParserTest < Minitest::Test
  PARSER = Dev::Cli::CheckParser
  DECLARATION = Dev::Lifecycle::TargetDeclaration
  PLATFORM = Dev::Lifecycle::Platform
  RUN = Dev::Lifecycle::LauncherSpec::Script.new(command: "./bin/test.sh")
  NONE = Dev::Lifecycle::PackagerSpec::None.new

  def snappy_targets
    [
      DECLARATION.new(name: "snappy-editor", platforms: [PLATFORM::Linux64, PLATFORM::Macos], launcher: RUN, packager: NONE),
      DECLARATION.new(name: "snappy-tests", launcher: RUN, packager: NONE),
      DECLARATION.new(name: "snappy-format", launcher: RUN, packager: NONE),
      DECLARATION.new(name: "snappy-lib"),
    ]
  end

  test "declared_checks names the test/style entries carrying target:, in verb order; anything else is none" do
    Expect
    PARSER.new.declared_checks(YAML.safe_load(raw)) == declared

    Where
    raw                                                                        | declared
    "{ test: { target: snappy-tests } }"                                       | ["test"]
    "{ style: { target: snappy-format }, test: { target: snappy-tests } }"     | ["test", "style"]
    "{ test: { run: ./bin/test }, style: { target: snappy-format } }"          | ["style"]
    "{ test: { run: ./bin/test }, lint: { target: snappy-format } }"           | []
    "{ test: ./bin/test }"                                                     | []
    "{}"                                                                       | []
    "[test]"                                                                   | []
    "~"                                                                        | []
  end

  test "parse_all reads each check's target: as a pattern in the one grammar, and only the entries that carry one" do
    Given
    raw = YAML.safe_load(<<~YAML)
      up: { run: ./bin/setup }
      test:
        desc: Run the tests
        target: snappy-tests
      style: { target: snappy-editor }
    YAML

    When
    checks = PARSER.new.parse_all(raw, snappy_targets)

    Then "a partial name over a platform axis is kept as the pattern `dev run` resolves for the host"
    checks.keys == ["test", "style"]
    checks["test"] == Dev::Lifecycle::TargetPattern.parse("snappy-tests", snappy_targets)
    checks["style"] == Dev::Lifecycle::TargetPattern.parse("snappy-editor", snappy_targets)
    checks["style"].targets.map(&:name) == ["snappy-editor-linux64", "snappy-editor-macos"]
  end

  test "parse_all with no check declared is none" do
    Expect
    PARSER.new.parse_all({ "test" => { "run" => "./bin/test" } }, snappy_targets) == {}
  end

  test "a check is target: alone — #{fault} is refused with the fix named" do
    When
    PARSER.new.parse_all({ "test" => YAML.safe_load(entry) }, snappy_targets)

    Then
    error = raises(error_class)
    error.message.include?("command 'test'")
    error.message.include?(says)

    Where
    fault                   | entry                                              | error_class | says
    "a run: beside it"      | "{ target: snappy-tests, run: ./bin/test }"        | PARSER::CheckBodyError | "declares `run:` beside `target:`"
    "children"              | "{ target: snappy-tests, commands: { u: { run: x } } }" | PARSER::CheckChildrenError | "a check has no subcommands"
    "an unknown key"        | "{ target: snappy-tests, environment: host }"      | PARSER::UnknownCheckKeyError  | "declares `environment:` beside `target:`"
    "a target: not a name"  | "{ target: [snappy-tests] }"                       | PARSER::InvalidCheckError     | "got [\"snappy-tests\"]"
    "an empty target:"      | "{ target: '' }"                                   | PARSER::InvalidCheckError     | "got \"\""
    "a nil target:"         | "{ target: ~ }"                                    | PARSER::InvalidCheckError     | "got nil"
    "a target without run:" | "{ target: snappy-lib }"                           | PARSER::CheckNotRunnableError | "names a target without a `run:` — `dev test` runs it, so declare `run:` on target 'snappy-lib'"
  end

  test "a target: no declaration admits surfaces from the grammar: #{name}" do
    When
    PARSER.new.parse_all({ "style" => { "target" => name } }, snappy_targets)

    Then
    raises error_class

    Where
    name                      | error_class
    "snappy"                  | Dev::Lifecycle::TargetPattern::UnknownTargetError
    "snappy-editor-win64"     | Dev::Lifecycle::TargetPattern::UnsupportedPlatformError
    "snappy-tests-release"    | Dev::Lifecycle::TargetPattern::UnsupportedConfigError
    "snappy-editor-macos-x"   | Dev::Lifecycle::TargetPattern::TrailingSegmentError
  end
end
