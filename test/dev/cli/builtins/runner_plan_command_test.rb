# typed: false
# frozen_string_literal: true

require "test_helper"
require "pathname"
require "tmpdir"
require "support/fleet_fixtures"
require "support/recording_ui"
require "dev/cli/builtins/runner_plan_command"
require "dev/cli/execution_context"
require "dev/cli/fleet_host_reader"
require "dev/runner_discovery"
require "dev/runner_registry"

# GitHub for the plan/apply command tests: every runner online with the
# agent labels, no groups, `busy` as the table says. Nothing else asked.
class PlanCommandRegistryFake
  def initialize(busy: {})
    @busy = busy
  end

  def find(scope:, name:)
    Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: ["ai-ask", "ai-edit"], status: "online")
  end

  def group(org:, name:)
    nil
  end

  def group_repositories(org:, group_id:)
    []
  end

  def busy?(scope:, name:)
    @busy.fetch(name, false)
  end
end unless defined?(PlanCommandRegistryFake)

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::RunnerPlanCommandTest < Minitest::Test
  include FleetFixtures
  include ParsedArgsHelper

  def setup
    @root = Pathname.new(Dir.mktmpdir)
    @home = (@root / "home").to_s
    FileUtils.mkdir_p(@home)
    @ui = RecordingUi.new
    @context = Dev::Cli::ExecutionContext.new(ui: @ui, project: nil)
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def stage(plan)
    dir = @root / "stage"
    dir.mkpath
    (dir / "plan.yml").write(plan.render)
    dir.to_s
  end

  def command(hostname: HOST)
    reader = Dev::Cli::FleetHostReader.new(
      discovery: Dev::RunnerDiscovery.new(home: @home), registry: PlanCommandRegistryFake.new,
      runner_user_factory: ->(_ui) { nil }, hostname: -> { hostname },
    )
    Dev::Cli::Builtins::RunnerPlanCommand.new(reader: reader)
  end

  # What the host's tree looks like, for the "writes nothing" check.
  def tree
    Dir.glob("#{@root}/**/*", File::FNM_DOTMATCH).sort.map { |path| [path, File.file?(path) ? File.read(path) : nil] }
  end

  test "traits: a visible Environment leaf taking the archive, never stamping" do
    Given
    plan = command

    Expect
    plan.hidden? == false
    plan.category == Dev::Cli::Command::Category::Environment
    plan.stamps? == false
    plan.desc.lines.first.strip == "Print what a fleet's plan would change on this host — nothing is written"
    plan.synopsis == "<archive>"
    plan.positionals.map(&:placeholder) == ["<archive>"]
    plan.flags == []
  end

  test "the diff is printed under a frame naming the generation and the host — enrolls, amends, retires, group changes, the unchanged, another owner's — and nothing is written" do
    Given "the agent at 1.2.0 with one slot, a lane the plan lacks and JPDuchesne/snappy's build host; the plan: two agent slots and the group"
    write_enrollment(@home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow", registration: agent_registration(version: "1.2.0"))
    write_enrollment(@home, "actions-runner-cellbound-3d", scope: "d3mlabs/cellbound-3d", name: "box", registration: lane_registration)
    write_enrollment(@home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "box", registration: snappy_registration)
    archive = stage(fleet_plan(families: [agent_family(2)]))
    before = tree

    When
    command.call(args: parsed_args(command, [archive]), context: @context)

    Then
    @ui.rows == [
      [:frame, "d3mlabs/fleet@2.4.0 on box", 0],
      [:note, "{{!}} amend d3mlabs:ai-flow:agent in place: role ai-flow:agent@1.2.0 → ai-flow:agent@1.3.0; " \
        "group d3mlabs:ai-flow: absent at d3mlabs — register creates it; slots 1 → 2; record no fleet → d3mlabs/fleet@2.4.0", 1],
      [:note, "{{x}} retire d3mlabs/cellbound-3d:build-host: 1 slot (box)", 1],
      [:note, "{{!}} group d3mlabs:ai-flow: absent at d3mlabs — register creates it; grant d3mlabs/dev, d3mlabs/plans", 1],
      [:note, "· JPDuchesne/snappy:build-host — JPDuchesne's, not this fleet's", 1],
    ]
    tree == before
  end

  test "a host the plan matches, carrying another owner's family beside, reads as nothing to apply: the family is named and left alone" do
    Given
    write_enrollment(@home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow",
      registration: agent_registration(fleet: FLEET, generation: GENERATION))
    write_enrollment(@home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "box", registration: snappy_registration)
    archive = stage(fleet_plan(families: [agent_family(1)], groups: []))

    When
    command.call(args: parsed_args(command, [archive]), context: @context)

    Then
    @ui.rows == [
      [:frame, "d3mlabs/fleet@2.4.0 on box", 0],
      [:note, "{{v}} d3mlabs:ai-flow:agent as declared", 1],
      [:note, "· JPDuchesne/snappy:build-host — JPDuchesne's, not this fleet's", 1],
      [:note, "{{v}} nothing to apply — box is as d3mlabs/fleet@2.4.0 declares it", 1],
    ]
  end

  test "a host the plan already matches reads as nothing to apply, each family as declared" do
    Given
    write_enrollment(@home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow",
      registration: agent_registration(fleet: FLEET, generation: GENERATION))
    archive = stage(fleet_plan(families: [agent_family(1)], groups: []))

    When
    command.call(args: parsed_args(command, [archive]), context: @context)

    Then
    @ui.rows == [
      [:frame, "d3mlabs/fleet@2.4.0 on box", 0],
      [:note, "{{v}} d3mlabs:ai-flow:agent as declared", 1],
      [:note, "{{v}} nothing to apply — box is as d3mlabs/fleet@2.4.0 declares it", 1],
    ]
  end

  test "a family nothing here holds is an enroll line" do
    Given
    archive = stage(fleet_plan(families: [agent_family(3)], groups: []))

    When
    command.call(args: parsed_args(command, [archive]), context: @context)

    Then
    @ui.rows == [
      [:frame, "d3mlabs/fleet@2.4.0 on box", 0],
      [:note, "{{v}} enroll d3mlabs:ai-flow:agent: 3 slots, role ai-flow:agent@1.3.0, confined", 1],
    ]
  end

  test "a host the plan does not declare is said as such: the fleet does not know it" do
    Given
    write_enrollment(@home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow", registration: agent_registration)
    archive = stage(fleet_plan)

    When
    command(hostname: "elsewhere").call(args: parsed_args(command, [archive]), context: @context)

    Then
    @ui.rows == [
      [:frame, "d3mlabs/fleet@2.4.0 on elsewhere", 0],
      [:note, "{{?}} elsewhere is in no `hosts:` of d3mlabs/fleet@2.4.0's plan — the fleet does not know this host; nothing to apply here", 1],
    ]
  end

  test "the archive positional is required" do
    When
    command.call(args: parsed_args(command, []), context: @context)

    Then
    e = raises(Dev::Cli::Builtins::RunnerPlanCommand::UnnamedArchiveError)
    e.message == "dev runner plan takes the fleet's archive: `dev runner plan <archive>`"
  end

  test "a plan of a schema this dev does not read is refused naming `dev up`" do
    Given
    dir = @root / "newer"
    dir.mkpath
    (dir / "plan.yml").write("schema: 2\ngeneration: {}\n")

    When
    command.call(args: parsed_args(command, [dir.to_s]), context: @context)

    Then
    e = raises(Dev::Fleet::Plan::UnknownSchemaError)
    e.message == "the plan is schema 2, and this dev reads schema 1 — a newer dev wrote it; run `dev up` on this host"
  end
end
