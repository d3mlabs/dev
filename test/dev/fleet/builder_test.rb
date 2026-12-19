# typed: false
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "pathname"
require "tmpdir"
require "yaml"
require "dev/fleet/builder"
require "dev/fleet/plan"
require "dev/fleet/planner"
require "dev/fleet/repository_visibility"
require "dev/fleet/role_source"
require "dev/lifecycle"
require "dev/runner_role"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::BuilderTest < Minitest::Test
  POOLS = <<~YAML
    d3mlabs:
      ai-flow:
        agent:
          role: ai-flow:agent
          repos: [d3mlabs/dev]
          hosts: { JPSFF: 2 }
    hosts:
      JPSFF: { wsl_memory: 48GB }
  YAML

  # The one role the lock would pin.
  class AgentOnly < Dev::Fleet::RoleSource
    def read(address)
      raise RoleError, "ai-flow's roles archive publishes no runner role '#{address.name}'" unless address.name == "agent"

      declaration = Dev::RunnerRole::Declaration.new(name: "agent", labels: ["ai-ask"], workflows: [".github/workflows/ai-commands.yml"])
      Dev::RunnerRole::AddressedDeclaration.new(address: address.at("1.3.0"), repo: "d3mlabs/ai-flow", ref: "1.3.0", version: "1.3.0", declaration: declaration)
    end
  end

  class NothingPublic < Dev::Fleet::RepositoryVisibility
    def public?(_repo)
      false
    end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("fleet-builder-"))
    @project = @root / "fleet"
    @project.mkpath
    @stage = @root / "stage"
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def builder(pools: Pathname.new("pools.yml"))
    planner = Dev::Fleet::Planner.new(roles: AgentOnly.new, repositories: NothingPublic.new)
    Dev::Fleet::Builder.new(project_root: @project, pools: pools, planner: planner)
  end

  def target
    Dev::Lifecycle::Target.new(declaration: Dev::Lifecycle::TargetDeclaration.new(name: "fleet", desc: "The fleet", builder: Dev::Lifecycle::BuilderSpec::Fleet.new))
  end

  test "the stage is one file, plan.yml: the plan of the pools file at the fleet's version" do
    Given
    (@project / "pools.yml").write(POOLS)
    (@project / "VERSION").write("2.4.0\n")

    When
    builder.build(target, @stage)

    Then
    @stage.children.map { |child| child.basename.to_s } == ["plan.yml"]
    plan = Dev::Fleet::Plan.parse((@stage / "plan.yml").read)
    plan.generation.version == "2.4.0"
    plan.generation.roles == { "ai-flow" => Dev::Fleet::Plan::RolePin.new(repo: "d3mlabs/ai-flow", version: "1.3.0") }
    plan.hosts.map { |host| host.host.name } == ["JPSFF"]
    plan.hosts.first.families.map { |family| [family.id.to_s, family.slots] } == [["d3mlabs:ai-flow:agent", 2]]
    plan.groups.first.repos == ["d3mlabs/dev"]
  end

  test "the pools file is read where the target names it" do
    Given
    (@project / "fleet").mkpath
    (@project / "fleet/pools.yml").write(POOLS)
    (@project / "VERSION").write("2.4.0\n")

    When
    builder(pools: Pathname.new("fleet/pools.yml")).build(target, @stage)

    Then
    (@stage / "plan.yml").file?
  end

  test "the manifest records the builder as fleet, at the plan schema it writes; the one option is pools" do
    Expect
    builder.name == "fleet"
    builder.version == "1"
    builder.target_options_schema == ["pools"]
  end

  test "a missing pools file is refused naming the path and the option" do
    Given
    (@project / "VERSION").write("2.4.0\n")

    When
    builder.build(target, @stage)

    Then
    e = raises(Dev::Fleet::Builder::PoolsFileMissingError)
    e.message == "the fleet's pools file is not at #{@project}/pools.yml — the `fleet` builder reads `pools.yml` (`builder: { fleet: " \
      "{ pools: <path> } }` names another)"
  end

  test "a fleet with no VERSION has no generation to write" do
    Given
    (@project / "pools.yml").write(POOLS)

    When
    builder.build(target, @stage)

    Then
    e = raises(Dev::Fleet::Builder::NoVersionError)
    e.message == "the fleet keeps no VERSION — a plan's generation is the fleet's version, which `dev release` bumps; declare one"
  end

  test "what the pools file or the join refuses surfaces from the build as is, with the pool named" do
    Given
    (@project / "pools.yml").write(<<~YAML)
      d3mlabs:
        ai-flow:
          planner: { role: ai-flow:planner, hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML
    (@project / "VERSION").write("2.4.0\n")

    When
    builder.build(target, @stage)

    Then
    e = raises(Dev::Fleet::Planner::RoleUnreadableError)
    e.message == "pool d3mlabs:ai-flow:planner: `role: ai-flow:planner` — ai-flow's roles archive publishes no runner role 'planner'"
  end
end
