# typed: false
# frozen_string_literal: true

require "test_helper"
require "rbconfig"
require "stringio"
require "dev/cli/builtins/version_command"
require "dev/cli/execution_context"
require "dev/version"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::VersionCommandTest < Minitest::Test
  include SorbetHelper

  test "`dev version` prints this dev's version, one line, nothing else — what ContainerDevProvisioner parses" do
    Given
    out = StringIO.new
    command = Dev::Cli::Builtins::VersionCommand.new(out:)

    When
    command.call(args: parsed_args(command, []), context: context)

    Then
    out.string == "#{Dev::Version.current}\n"
  end

  test "`dev version --ruby` prints the Ruby this dev runs on — its version and the interpreter's path — one line, for a probe of the installed tree (dev#939)" do
    Given
    out = StringIO.new
    command = Dev::Cli::Builtins::VersionCommand.new(out:)

    When
    command.call(args: parsed_args(command, ["--ruby"]), context: context)

    Then
    out.string == "ruby #{RUBY_VERSION} #{RbConfig.ruby}\n"
  end

  test "the flag is declared, so `dev help version` lists it and the parser admits it" do
    Expect
    Dev::Cli::Builtins::VersionCommand.new(out: StringIO.new).flags.map(&:name) == ["--ruby"]
  end

  private

  def context
    Dev::Cli::ExecutionContext.new(ui: typed_mock(Dev::Ui))
  end
end
