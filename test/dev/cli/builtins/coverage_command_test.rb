# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/coverage_command"
require "dev/coverage"
require "pathname"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::CoverageCommandTest < Minitest::Test
  include SorbetHelper

  COMMAND = Dev::Cli::Builtins::CoverageCommand

  test "traits: a Workflow verb with the --base flag, staleness-exempt, never stamping" do
    Given
    command = COMMAND.new(accessor: typed_mock(Dev::Coverage::Accessor))

    Expect
    command.category == Dev::Cli::Command::Category::Workflow
    command.flags.map(&:name) == ["--base"]
    command.flags.first.takes_value?
    command.staleness_exempt?
    !command.stamps?
    !command.hidden?
    command.desc == "Judge the lines this branch adds or changes against the coverage report dev test wrote"
  end

  test "call checks the working tree against the default base" do
    Given
    accessor = typed_mock(Dev::Coverage::Accessor)
    command = COMMAND.new(accessor:)

    When
    command.call(args: no_args, context: build_context)

    Then
    1 * accessor.check(base: nil)
  end

  test "--base reaches the accessor as the ref" do
    Given
    accessor = typed_mock(Dev::Coverage::Accessor)
    command = COMMAND.new(accessor:)

    When
    command.call(args: parsed_args(command, ["--base", "origin/release"]), context: build_context)

    Then
    1 * accessor.check(base: "origin/release")
  end

  test "a positional is refused: the patch is the working tree's" do
    Given
    accessor = typed_mock(Dev::Coverage::Accessor)
    command = COMMAND.new(accessor:)

    When
    command.call(args: parsed_args(command, ["lib/x.rb"]), context: build_context)

    Then
    0 * accessor.check
    e = raises COMMAND::UnexpectedArgumentError
    e.message.include?("unexpected argument 'lib/x.rb'")
    e.message.include?("--base <ref>")
  end

  private

  def build_context
    Dev::Cli::ExecutionContext.new(
      ui: typed_mock(Dev::Ui),
      project: Dev::Cli::ProjectContext.new(name: "TestProject", root: Pathname("/tmp/coverage-command-test")),
    )
  end
end
