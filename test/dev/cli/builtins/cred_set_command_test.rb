# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/cred_set_command"
require "stringio"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::CredSetCommandTest < Minitest::Test
  include SorbetHelper

  test "traits: exempt from staleness (host-global), never stamps, workflow section" do
    Given "the builtin"
    command = Dev::Cli::Builtins::CredSetCommand.new(accessor: typed_mock(Dev::CredentialAccessor), input: StringIO.new)

    Expect "the declarative traits"
    command.staleness_exempt? == true
    command.stamps? == false
    command.category == Dev::Cli::Command::Category::Workflow
    command.desc == "Store a credential, its value read from stdin (or asked hidden at a terminal)"
    command.positionals.map(&:usage) == ["<namespace>", "<key>"]
  end

  test "call forwards its argv, its stdin and the context's Ui to the accessor's set" do
    Given "a cred set leaf over an expecting accessor"
    input = StringIO.new("value\n")
    ui = typed_mock(Dev::Ui)
    accessor = typed_mock(Dev::CredentialAccessor)
    command = Dev::Cli::Builtins::CredSetCommand.new(accessor: accessor, input: input)

    When "running cred set"
    command.call(args: parsed_args(command, ["ai-flow", "cursor_api_key"]), context: Dev::Cli::ExecutionContext.new(ui: ui))

    Then "the accessor stores the credential"
    1 * accessor.set(["ai-flow", "cursor_api_key"], input: input, ui: ui)
  end
end
