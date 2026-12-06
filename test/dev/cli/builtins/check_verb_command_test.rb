# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/cli/builtins/check_verb_command"
require "dev/cli/builtins/run_command"
require "dev/cli/dispatch_resolver"
require "dev/cli/flag_vocabulary"
require "dev/cli/lifecycle_executor"
require "dev/lifecycle"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::CheckVerbCommandTest < Minitest::Test
  include SorbetHelper

  RUN = Dev::Cli::Builtins::RunCommand
  PLATFORM = Dev::Lifecycle::Platform
  LAUNCHER = Dev::Lifecycle::LauncherSpec::Script.new(command: "./bin/test.sh")
  NONE = Dev::Lifecycle::PackagerSpec::None.new
  RUN_FLAGS = [
    Dev::Cli::Flag.new(RUN::NO_BUILD_FLAG),
    *Dev::Cli::DispatchResolver::FLAGS,
  ].freeze

  def declarations
    [
      Dev::Lifecycle::TargetDeclaration.new(name: "snappy-tests", launcher: LAUNCHER, packager: NONE),
      Dev::Lifecycle::TargetDeclaration.new(
        name: "snappy-editor", platforms: [PLATFORM::Linux64, PLATFORM::Macos], launcher: LAUNCHER, packager: NONE,
      ),
    ]
  end

  def pattern(name)
    Dev::Lifecycle::TargetPattern.parse(name, declarations)
  end

  def run_mock
    run = typed_mock(RUN)
    run.stubs(:flags).returns(RUN_FLAGS)
    run.stubs(:opaque_args?).returns(false)
    run
  end

  def run_args(run, words)
    Dev::Cli::FlagVocabulary.new.parse(run, path: ["run"], args: words)
  end

  def context
    Dev::Cli::ExecutionContext.new(ui: RecordingUi.new, project: nil)
  end

  test "the verb is `dev run <target>`: it lists under Lifecycle, takes run's flags, and names the target" do
    Given
    run = run_mock
    command = Dev::Cli::Builtins::CheckVerbCommand.new(verb: "test", pattern: pattern("snappy-tests"), run:)

    Expect
    command.category == Dev::Cli::Command::Category::Lifecycle
    command.flags == RUN_FLAGS
    command.desc.include?("dev run snappy-tests")
    command.desc.include?("test check")
    command.synopsis == "[-- <arg>…]"
    command.positionals.map(&:name) == ["arg"]
    !command.staleness_exempt?
  end

  test "dev #{verb} #{words.join(" ")} runs `run #{expected.join(" ")}` through the executor" do
    Given
    run = run_mock
    executor = typed_mock(Dev::Cli::LifecycleExecutor)
    command = Dev::Cli::Builtins::CheckVerbCommand.new(verb:, pattern: pattern(target), run:, executor:)
    ctx = context

    When
    command.call(args: parsed_args(command, words), context: ctx)

    Then "the one run instance ran on the argv the check spells, the trailing words as given"
    1 * executor.execute(run, args: run_args(run, expected), context: ctx)

    Where
    verb    | target          | words                                     | expected
    "test"  | "snappy-tests"  | []                                        | ["snappy-tests"]
    "test"  | "snappy-tests"  | ["--", "-v", "--seed", "7"]               | ["snappy-tests", "--", "-v", "--seed", "7"]
    "test"  | "snappy-tests"  | ["--no-build", "--", "-v"]                | ["snappy-tests", "--no-build", "--", "-v"]
    "style" | "snappy-editor" | ["--runner", "linux", "--container"]      | ["snappy-editor", "--runner", "linux", "--container"]
  end

  test "a word before `--` is refused naming where the target's words go" do
    Given
    run = run_mock
    executor = typed_mock(Dev::Cli::LifecycleExecutor)
    command = Dev::Cli::Builtins::CheckVerbCommand.new(verb: "test", pattern: pattern("snappy-tests"), run:, executor:)

    When
    command.call(args: parsed_args(command, ["verbose"]), context:)

    Then
    error = raises(Dev::Cli::Builtins::CheckVerbCommand::UnexpectedArgumentError)
    error.message.include?("dev test: unexpected argument 'verbose'")
    error.message.include?("go after `--`")
    0 * executor.execute
  end
end
