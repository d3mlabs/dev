# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/deps_path_command"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::DepsPathCommandTest < Minitest::Test
  include SorbetHelper

  test "traits: exempt from staleness (a lockfile query, not a consumer), never stamps, lifecycle section" do
    Given "the builtin"
    command = Dev::Cli::Builtins::DepsPathCommand.new

    Expect "the declarative traits"
    command.staleness_exempt? == true
    command.stamps? == false
    command.category == Dev::Cli::Command::Category::Environment
  end

  test "call builds the accessor over the project in hand and asks it for the path" do
    Given "a factory that records its root and an expecting accessor"
    root = Pathname.new("/tmp/deps-test")
    accessor = typed_mock(Dev::Deps::Accessor)
    factory_roots = []
    command = Dev::Cli::Builtins::DepsPathCommand.new(
      accessor_factory: ->(project_root) {
        factory_roots << project_root
        accessor
      },
    )

    When "running deps path"
    command.call(args: parsed_args(command, ["SML-server-linux64"]), context: build_context(root))

    Then "the accessor was scoped to the project root and asked for the path"
    1 * accessor.print_path(["SML-server-linux64"])
    factory_roots == [root]
  end

  test "the default factory wires a real accessor over the project lockfile" do
    Given "a command with its default collaborators over an empty project"
    root = Pathname.new(Dir.mktmpdir("deps-default-"))
    command = Dev::Cli::Builtins::DepsPathCommand.new

    When "running deps path with no target"
    command.call(args: no_args, context: build_context(root))

    Then "the real accessor answers with its own usage contract"
    raises Dev::Deps::Accessor::UsageError

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "usage: the synopsis is the two forms, and the positionals describe the target and the qualifier" do
    Given "the builtin"
    command = Dev::Cli::Builtins::DepsPathCommand.new

    Expect "a target alone, or qualified by its integration"
    command.synopsis == "<target> | <integration> <target>"
    command.positionals.map(&:name) == ["target", "integration"]
  end

  private

  def build_context(project_root)
    Dev::Cli::ExecutionContext.new(
      ui: typed_mock(Dev::Ui),
      project: Dev::Cli::ProjectContext.new(name: "TestProject", root: project_root),
    )
  end
end
