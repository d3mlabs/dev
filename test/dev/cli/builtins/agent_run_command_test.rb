# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/agent_run_command"
require "stringio"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::AgentRunCommandTest < Minitest::Test
  include SorbetHelper

  test "#{words.inspect} hands the prompt file and every flag to the accessor, over the command's out and err" do
    Given
    accessor = typed_mock(Dev::Agent::Accessor)
    out = StringIO.new
    err = StringIO.new
    command = Dev::Cli::Builtins::AgentRunCommand.new(accessor: accessor, out: out, err: err)

    When
    command.call(args: parsed_args(command, words), context: build_context)

    Then
    1 * accessor.run("prompt.md", cwd: "/work", model: model, force: force, json: json, resume: resume, out: out, err: err) >> result

    Where
    words                                                                                        | model  | force | json  | resume
    ["prompt.md", "--cwd", "/work"]                                                              | nil    | false | false | nil
    ["--cwd", "/work", "prompt.md", "--model", "m1", "--force", "--json", "--resume", "sess-1"]  | "m1"   | true  | true  | "sess-1"
  end

  test "#{words.inspect} is a usage error: #{reason}" do
    Given
    command = Dev::Cli::Builtins::AgentRunCommand.new(accessor: typed_mock(Dev::Agent::Accessor), out: StringIO.new, err: StringIO.new)

    When
    command.call(args: parsed_args(command, words), context: build_context)

    Then
    error = raises Dev::Agent::Accessor::UsageError
    error.message == Dev::Cli::Builtins::AgentRunCommand::USAGE

    Where
    words                               | reason
    []                                  | "nothing"
    ["prompt.md"]                       | "no --cwd"
    ["--cwd", "/work"]                  | "no prompt file"
    ["a.md", "b.md", "--cwd", "/work"]  | "two prompt files"
  end

  test "the leaf's shape: a workflow command, staleness-exempt, with the positional and the five flags the usage spells" do
    Given
    command = Dev::Cli::Builtins::AgentRunCommand.new(accessor: typed_mock(Dev::Agent::Accessor))

    Expect
    command.category == Dev::Cli::Command::Category::Workflow
    command.staleness_exempt?
    command.positionals.map(&:name) == ["prompt-file"]
    command.flags.map(&:name) == %w[--cwd --model --force --json --resume]
    command.flags.select(&:takes_value?).map(&:name) == %w[--cwd --model --resume]
  end

  private

  def result
    Dev::Agent::RunResult.new(session_id: "s", stop_reason: "end_turn", text: "t", model: nil, resumes: [])
  end

  def build_context
    Dev::Cli::ExecutionContext.new(ui: typed_mock(Dev::Ui))
  end
end
