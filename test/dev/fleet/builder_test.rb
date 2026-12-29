# typed: false
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "pathname"
require "tmpdir"
require "yaml"
require "dev/fleet/builder"
require "dev/fleet/pinned_project"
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
        workflows: [{ ai-flow: .github/workflows/ai-commands.yml }]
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

      declaration = Dev::RunnerRole::Declaration.new(name: "agent", labels: ["ai-ask"])
      Dev::RunnerRole::AddressedDeclaration.new(address: address.at("1.3.0"), repo: "d3mlabs/ai-flow", ref: "1.3.0", version: "1.3.0", declaration: declaration)
    end

    def pinned(project)
      raise UnpinnedProjectError, "the lock pins no gh release named #{project} (it pins: ai-flow)" unless project == "ai-flow"

      Dev::Fleet::PinnedProject.new(name: "ai-flow", repo: "d3mlabs/ai-flow", version: "1.3.0")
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
    git_init(@project)
    git_remote(@project, "git@github.com:d3mlabs/fleet.git")
  end

  def git_init(root)
    system("git", "-C", root.to_s, "init", "-q", exception: true)
  end

  def git_remote(root, url)
    system("git", "-C", root.to_s, "remote", "add", "origin", url, exception: true)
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
    plan.generation.fleet == "d3mlabs/fleet"
    plan.generation.version == "2.4.0"
    plan.generation.roles == { "ai-flow" => Dev::Fleet::Plan::RolePin.new(repo: "d3mlabs/ai-flow", version: "1.3.0") }
    plan.hosts.map { |host| host.host.name } == ["JPSFF"]
    plan.hosts.first.families.map { |family| [family.id.to_s, family.slots] } == [["d3mlabs:ai-flow:agent", 2]]
    plan.groups.first.repos == ["d3mlabs/dev"]
    plan.groups.first.contract.workflows == ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v1"]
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
    builder.version == "2"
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

  test "a checkout whose origin is not a GitHub repo's names no fleet: refused naming the remote" do
    Given
    other = @root / "elsewhere"
    other.mkpath
    git_init(other)
    git_remote(other, "https://gitlab.com/d3mlabs/fleet.git")
    (other / "pools.yml").write(POOLS)
    (other / "VERSION").write("2.4.0\n")
    planner = Dev::Fleet::Planner.new(roles: AgentOnly.new, repositories: NothingPublic.new)

    When
    Dev::Fleet::Builder.new(project_root: other, pools: Pathname.new("pools.yml"), planner: planner).build(target, @stage)

    Then
    e = raises(Dev::Fleet::Builder::NoOriginError)
    e.message == "the fleet's generation is named by its repo, read from the checkout's `origin` remote, and #{other} has no " \
      "GitHub origin to read: origin remote is not a GitHub URL: https://gitlab.com/d3mlabs/fleet.git"
  end

  test "a checkout with no origin names no fleet: refused naming git's own words" do
    Given
    other = @root / "unpushed"
    other.mkpath
    git_init(other)
    (other / "pools.yml").write(POOLS)
    (other / "VERSION").write("2.4.0\n")
    planner = Dev::Fleet::Planner.new(roles: AgentOnly.new, repositories: NothingPublic.new)

    When
    Dev::Fleet::Builder.new(project_root: other, pools: Pathname.new("pools.yml"), planner: planner).build(target, @stage)

    Then
    e = raises(Dev::Fleet::Builder::NoOriginError)
    e.message.start_with?("the fleet's generation is named by its repo, read from the checkout's `origin` remote, and #{other} has no GitHub origin to read: git remote get-url origin failed in #{other}:")
  end

  test "a pools file placing a family of another owner's scope is refused naming the line: the owner is the origin's" do
    Given "d3mlabs/fleet's pools file declaring JPDuchesne/snappy's build host"
    (@project / "pools.yml").write(<<~YAML)
      JPDuchesne/snappy:
        build-host: { labels: [snappy], hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML
    (@project / "VERSION").write("2.4.0\n")

    When
    builder.build(target, @stage)

    Then
    e = raises(Dev::Fleet::PoolsParser::AnotherOwnersScopeError)
    e.message == "`JPDuchesne/snappy:` places families of JPDuchesne's scope, and this pools file is d3mlabs's — an owner places its " \
      "own families; a lane at another owner's repo is that owner's to declare, in JPDuchesne's fleet"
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
