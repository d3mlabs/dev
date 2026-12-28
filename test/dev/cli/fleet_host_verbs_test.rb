# typed: false
# frozen_string_literal: true

require "test_helper"
require "stringio"
require "support/fleet_fixtures"
require "dev/cli/builtins/runner_grant_command"
require "dev/cli/builtins/runner_register_command"
require "dev/cli/builtins/runner_unregister_command"
require "dev/cli/execution_context"
require "dev/cli/fleet_host_verbs"
require "dev/cli/plan_role_resolver"
require "dev/fleet/diff"
require "dev/ui"

transform!(RSpock::AST::Transformation)
class Dev::Cli::FleetHostVerbsTest < Minitest::Test
  include FleetFixtures

  # Each verb with its real vocabulary — so the words must parse as the
  # service would parse them — its `call` recording the argv it was
  # handed and the context.
  module Recording
    attr_reader :calls

    def call(args:, context:)
      @calls ||= []
      @calls << { words: args.words, context: context }
    end
  end

  class RecordingRegister < Dev::Cli::Builtins::RunnerRegisterCommand
    include Recording
    attr_reader :role_resolver

    def initialize(role_resolver:)
      super(role_resolver: role_resolver, runner_user_factory: ->(_ui) { nil })
      @role_resolver = role_resolver
    end
  end

  class RecordingUnregister < Dev::Cli::Builtins::RunnerUnregisterCommand
    include Recording
  end

  class RecordingGrant < Dev::Cli::Builtins::RunnerGrantCommand
    include Recording
  end

  def setup
    @context = Dev::Cli::ExecutionContext.new(ui: Dev::NoUi.new(out: StringIO.new), project: nil)
    @registers = []
    @unregister = RecordingUnregister.new(runner_user_factory: ->(_ui) { nil })
    @grant = RecordingGrant.new(runner_user_factory: ->(_ui) { nil })
    @verbs = Dev::Cli::FleetHostVerbs.new(
      context: @context,
      register_factory: ->(role_resolver) { RecordingRegister.new(role_resolver: role_resolver).tap { |command| @registers << command } },
      unregister: @unregister,
      grant: @grant,
    )
  end

  test "a pinned org family enrolls whole: `register --role <address> --slots <n> --yes`, the role read from the plan for that family" do
    Given
    plan = fleet_plan(families: [agent_family(3)])

    When
    @verbs.register_family(plan: plan, family: agent_family(3))

    Then
    @registers.length == 1
    register = @registers.first
    register.calls == [{ words: ["--role", "ai-flow:agent", "--slots", "3", "--yes"], context: @context }]
    register.role_resolver.is_a?(Dev::Cli::PlanRoleResolver)
    register.role_resolver.resolve("ai-flow:agent", project: nil, checkout_repo: -> { raise }).role.name == "agent"
  end

  test "a kept or added slot enrolls in its own dir under its own name: `register --role <address> --dir <dir> --name <name> --yes`" do
    Given
    plan = fleet_plan(families: [agent_family(2)])
    slot = Dev::Fleet::Diff::Slot.new(id: id("d3mlabs:ai-flow:agent:2"), name: "box-agent-2", dir: "/home/runner/actions-runner-agent-2", enrolled: true)

    When
    @verbs.register_slot(plan: plan, family: agent_family(2), slot: slot)

    Then
    @registers.first.calls == [{
      words: ["--role", "ai-flow:agent", "--dir", "/home/runner/actions-runner-agent-2", "--name", "box-agent-2", "--yes"], context: @context,
    }]
  end

  test "a repo-scoped family is the repo's own lane: `--repo <owner/repo>` beside the role or the labels" do
    Given "a pinned lane and an inline build host"
    pinned_lane = PLAN::Family.new(id: id("d3mlabs/cellbound-3d:agent"), slots: 1, role: agent_role)
    plan = fleet_plan(families: [pinned_lane, lane_family], groups: [])

    When
    @verbs.register_family(plan: plan, family: pinned_lane)
    @verbs.register_family(plan: plan, family: lane_family)

    Then
    @registers[0].calls.first[:words] == ["--role", "ai-flow:agent", "--repo", "d3mlabs/cellbound-3d", "--slots", "1", "--yes"]
    @registers[1].calls.first[:words] == ["--labels", "cellbound-3d", "--repo", "d3mlabs/cellbound-3d", "--slots", "1", "--yes"]
  end

  test "an inline role at an org is a human's pool: `--org --labels <labels> --group <group>`" do
    Given
    pool = PLAN::Family.new(id: id("d3mlabs:ue-hosted:build-host"), slots: 2, role: PLAN::Role.new(labels: ["ue", "gpu"], confined: false))
    plan = fleet_plan(families: [pool], groups: [])

    When
    @verbs.register_family(plan: plan, family: pool)

    Then
    @registers.first.calls == [{ words: ["--labels", "ue,gpu", "--org", "--group", "ue-hosted", "--slots", "2", "--yes"], context: @context }]
  end

  # dev#1217: the agent is the builtin spelled by name beside the pool's
  # labels — at the org in its group, or as a repo's own lane.
  test "dev's agent family enrolls as `--role agent --labels <labels>`, then its scope like a build host's — #{where}" do
    Given
    family = PLAN::Family.new(id: id(family_id), slots: 2, role: PLAN::Role.new(labels: ["ai-build", "ai-ask"], confined: true))
    plan = fleet_plan(families: [family], groups: [])

    When
    @verbs.register_family(plan: plan, family: family)

    Then
    @registers.first.calls == [{ words: ["--role", "agent", "--labels", "ai-build,ai-ask", *scope, "--slots", "2", "--yes"], context: @context }]

    Where
    where              | family_id              | scope
    "in an org group"  | "d3mlabs:agents:agent" | ["--org", "--group", "agents"]
    "at a repo"        | "d3mlabs/dev:agent"    | ["--repo", "d3mlabs/dev"]
  end

  test "a dropped slot is `unregister <slot id> --yes`" do
    Given
    slot = Dev::Fleet::Diff::Slot.new(id: id("d3mlabs:ai-flow:agent:3"), name: "box-agent-3", dir: "/home/runner/actions-runner-agent-3", enrolled: true)

    When
    @verbs.unregister(slot: slot)

    Then
    @unregister.calls == [{ words: ["d3mlabs:ai-flow:agent:3", "--yes"], context: @context }]
  end

  test "a group's selection moves by `grant <repo> <org>:<group>`, `--revoke` to take a repo out" do
    When
    @verbs.grant(repo: "d3mlabs/plans", group: id("d3mlabs:ai-flow"), revoke: false)
    @verbs.grant(repo: "d3mlabs/retired", group: id("d3mlabs:ai-flow"), revoke: true)

    Then
    @grant.calls == [
      { words: ["d3mlabs/plans", "d3mlabs:ai-flow"], context: @context },
      { words: ["d3mlabs/retired", "d3mlabs:ai-flow", "--revoke"], context: @context },
    ]
  end
end
