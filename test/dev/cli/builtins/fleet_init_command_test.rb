# typed: false
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "pathname"
require "tmpdir"
require "support/parsed_args_helper"
require "support/recording_ui"
require "dev/cli/builtins/fleet_init_command"
require "dev/cli/execution_context"
require "dev/fleet/deploy_workflow"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::FleetInitCommandTest < Minitest::Test
  include ParsedArgsHelper

  COMMAND = Dev::Cli::Builtins::FleetInitCommand

  def setup
    @root = Pathname(Dir.mktmpdir)
    @ui = RecordingUi.new
    @command = COMMAND.new
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def context
    Dev::Cli::ExecutionContext.new(ui: @ui, project: Dev::Cli::ProjectContext.new(name: "fleet", root: @root))
  end

  def workflow
    Dev::Fleet::DeployWorkflow.new(root: @root)
  end

  test "init writes the stub dev ships where `dev deploy runners` dispatches it, and says to commit it" do
    When
    @command.call(args: no_args, context: context)

    Then
    workflow.path.read == workflow.source.read
    workflow.mirror.state == Dev::Plan::Mirror::State::Current
    @ui.rows == [
      [:frame, "Fleet workflow stub (#{workflow.path})", 0],
      [:note, "{{v}} created #{workflow.path} — commit it so `dev deploy runners` can reach this fleet's hosts.", 1],
    ]
  end

  test "a stub behind the one this dev ships is rewritten; one the repo owns is left alone" do
    Given
    workflow.path.dirname.mkpath
    workflow.path.write("#{Dev::Fleet::DeployWorkflow::MARKER}\nname: old\n")

    When
    @command.call(args: no_args, context: context)

    Then
    workflow.mirror.state == Dev::Plan::Mirror::State::Current
    @ui.rows.last == [:note, "{{v}} updated #{workflow.path} — review with `git diff`, then commit.", 1]
  end

  test "a positional is refused: init takes none" do
    When
    @command.call(args: parsed_args(@command, ["prod"]), context: context)

    Then
    error = raises COMMAND::UnexpectedArgumentError
    error.message == "fleet init takes no argument: got \"prod\""
    !workflow.path.exist?
  end

  test "the verb's traits" do
    Expect
    @command.desc == "Write or update the fleet workflow stub `dev deploy runners` dispatches on each host"
    @command.category == Dev::Cli::Command::Category::Lifecycle
  end
end
