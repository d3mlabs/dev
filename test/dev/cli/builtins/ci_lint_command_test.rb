# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/ci_lint_command"
require "dev/cli/execution_context"
require "dev/fleet/inventory_reader"
require "dev/fleet/runs_on_lint"
require "dev/fleet/workflow_demands"
require "fileutils"
require "pathname"
require "support/fake_gh"
require "support/parsed_args_helper"
require "support/recording_ui"
require "support/table_role_declarations"
require "tmpdir"

# `dev ci lint` over a checkout under `acme/` (dev#1085): the repo read
# from `origin`, the fleet as `acme/fleet`, one line per demand in a
# frame, a failing label ending non-zero naming the fleet and the pool,
# a repo in no fleet one notice.
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::CiLintCommandTest < Minitest::Test
  include ParsedArgsHelper

  COMMAND = Dev::Cli::Builtins::CiLintCommand
  DEPLOYMENTS = "repos/acme/fleet/deployments?environment=runners&per_page=1"

  def setup
    @root = Pathname(Dir.mktmpdir("ci-lint-"))
    @ui = RecordingUi.new
    @gh = FakeGh.new(root: @root)
    system("git", "-C", @root.to_s, "init", "-q", exception: true)
    system("git", "-C", @root.to_s, "remote", "add", "origin", "git@github.com:acme/widgets.git", exception: true)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def context
    Dev::Cli::ExecutionContext.new(ui: @ui, project: Dev::Cli::ProjectContext.new(name: "widgets", root: @root))
  end

  def command
    COMMAND.new(lint_factory: lambda { |root|
      Dev::Fleet::RunsOnLint.new(
        demands: Dev::Fleet::WorkflowDemands.new(root: root, roles: TableRoleDeclarations.new),
        inventories: Dev::Fleet::InventoryReader.new(gh: @gh),
      )
    })
  end

  def write_workflow(text)
    dir = @root / ".github/workflows"
    dir.mkpath
    (dir / "ci.yml").write(text)
  end

  # acme/fleet's latest deploy: one lane of acme/widgets carrying `widgets`.
  def deployed
    facts = { "fleet" => "acme/fleet", "generation" => "2.4.0", "pools" => { "acme/widgets:build-host" => { "labels" => ["widgets"], "visibility" => "selected", "repos" => ["acme/widgets"] } } }
    payload = { "schema" => 1, "track" => "live", "builds" => [], "receipt" => facts }
    @gh.answers(["api", DEPLOYMENTS], with: [{ "id" => 7, "ref" => "v2.4.0", "payload" => payload }])
  end

  test "the command sits under `ci` as a workflow check that reads no lock, composed over gh and git at the checkout by default" do
    Expect
    command.desc == "Check the workflows' runs-on against the pools of this repo's fleet"
    command.category == Dev::Cli::Command::Category::Workflow
    command.staleness_exempt?
    COMMAND::DEFAULT_LINT_FACTORY.call(@root).is_a?(Dev::Fleet::RunsOnLint)
    COMMAND::DEFAULT_GIT_FACTORY.call(@root).capture(["remote", "get-url", "origin"]).strip == "git@github.com:acme/widgets.git"
  end

  test "every demand served: the fleet read as the origin owner's, one line per demand under the frame, a clean return" do
    Given
    deployed
    write_workflow("on: push\njobs:\n  lane:\n    runs-on: [self-hosted, widgets]\n")

    When
    command.call(args: no_args, context: context)

    Then
    @gh.paths == [DEPLOYMENTS]
    @ui.rows == [
      [:frame, "runs-on of acme/widgets against acme/fleet@2.4.0", 0],
      [:note, "{{v}} .github/workflows/ci.yml: job lane — `widgets` on acme/widgets:build-host", 1],
    ]
  end

  test "a label no pool serves prints its line, then refuses naming the fleet" do
    Given
    deployed
    write_workflow("on: push\njobs:\n  farm:\n    runs-on: [self-hosted, ue]\n")

    When
    command.call(args: no_args, context: context)

    Then
    e = raises Dev::Fleet::RunsOnLint::UnservedDemandError
    e.message == "acme/widgets's workflows ask for what no pool reaching it serves: .github/workflows/ci.yml: job farm: no pool of acme/fleet carries `ue` — ask acme/fleet for one"
    @ui.rows == [
      [:frame, "runs-on of acme/widgets against acme/fleet@2.4.0", 0],
      [:note, "{{x}} .github/workflows/ci.yml: job farm — no pool of acme/fleet carries `ue` — ask acme/fleet for one", 1],
    ]
  end

  test "a checkout whose workflows ask for no self-hosted runner says so under the frame" do
    Given
    deployed
    write_workflow("on: push\njobs:\n  unit:\n    runs-on: ubuntu-latest\n")

    When
    command.call(args: no_args, context: context)

    Then
    @ui.rows == [
      [:frame, "runs-on of acme/widgets against acme/fleet@2.4.0", 0],
      [:note, "{{v}} no workflow asks for a self-hosted runner", 1],
    ]
  end

  test "a repo in no fleet is one notice and a clean return, whatever its workflows ask" do
    Given
    @gh.refuses(["api", DEPLOYMENTS], with: "gh: Not Found (HTTP 404)")
    write_workflow("on: push\njobs:\n  farm:\n    runs-on: [self-hosted, ue]\n")

    When
    command.call(args: no_args, context: context)

    Then
    @ui.rows == [[:note, "{{?}} acme/widgets is in no fleet: its owner has no acme/fleet this login can see; nothing to hold its workflows against", 0]]
  end

  test "a checkout with no GitHub origin refuses naming what the repo is read from" do
    Given
    system("git", "-C", @root.to_s, "remote", "remove", "origin", exception: true)

    When
    command.call(args: no_args, context: context)

    Then
    e = raises COMMAND::NoOriginError
    e.message.start_with?("the repo whose fleet is read is named by the checkout's `origin` remote, and #{@root} has no GitHub origin to read: ")
    @gh.calls == []
  end

  test "lint takes no positional" do
    When
    command.call(args: parsed_args(command, ["extra"]), context: context)

    Then
    e = raises COMMAND::UnexpectedArgumentError
    e.message == "ci lint takes no argument: got \"extra\""
  end
end
