# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/host"
require "dev/fleet/plan"
require "dev/fleet/planner"
require "dev/fleet/pools_parser"
require "dev/fleet/repository_visibility"
require "dev/fleet/role_source"
require "dev/runner_family/id"
require "dev/runner_group_contract"
require "dev/runner_role"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::PlannerTest < Minitest::Test
  PLAN = Dev::Fleet::Plan
  AGENT_LABELS = %w[ai-ask ai-edit].freeze
  AGENT_WORKFLOWS = %w[.github/workflows/ai-commands.yml .github/workflows/origin-firing.yml].freeze

  # A roles archive as a table: what the fleet's lock would have pinned.
  class TableRoles < Dev::Fleet::RoleSource
    def initialize(declarations, repo: "d3mlabs/ai-flow", version: "1.3.0", project: "ai-flow")
      super()
      @declarations = declarations
      @repo = repo
      @version = version
      @project = project
    end

    def read(address)
      unless address.project == @project
        raise UnpinnedProjectError, "the lock pins no gh release named #{address.project} (it pins: #{@project})"
      end

      declaration = @declarations[address.name]
      raise Dev::Fleet::RoleSource::RoleError, "#{@project}'s roles archive at v#{@version} publishes no runner role '#{address.name}'" unless declaration

      Dev::RunnerRole::AddressedDeclaration.new(address: address.at(@version), repo: @repo, ref: @version, version: @version, declaration: declaration)
    end
  end

  # GitHub's answer, as a table; records what was asked.
  class TableVisibility < Dev::Fleet::RepositoryVisibility
    attr_reader :asked

    def initialize(public_repos)
      super()
      @public_repos = public_repos
      @asked = []
    end

    def public?(repo)
      @asked << repo
      @public_repos.include?(repo)
    end
  end

  def agent
    Dev::RunnerRole::Declaration.new(name: "agent", labels: AGENT_LABELS, workflows: AGENT_WORKFLOWS, confinement: Dev::RunnerRole::Confinement::CONFINED)
  end

  def reviewer
    Dev::RunnerRole::Declaration.new(name: "reviewer", labels: ["ai-review"], workflows: [".github/workflows/ai-commands.yml"])
  end

  # A role pinning no workflow: a tool's runner, placeable at a repo only.
  def builder
    Dev::RunnerRole::Declaration.new(name: "builder", labels: ["ue-build"])
  end

  def roles(**declarations)
    TableRoles.new({ "agent" => agent, "reviewer" => reviewer, "builder" => builder }.merge(declarations))
  end

  def planner(roles: self.roles, public_repos: [])
    Dev::Fleet::Planner.new(roles: roles, repositories: TableVisibility.new(public_repos))
  end

  def pools(text)
    Dev::Fleet::PoolsParser.new.parse(text)
  end

  def id(text)
    Dev::RunnerFamily::Id.parse(text)
  end

  test "the plan joins each pool with its role: pinned roles placed in the pool's group with their pins, inline ones build hosts; groups and generation follow" do
    Given
    file = pools(<<~YAML)
      d3mlabs:
        ai-flow:
          agent:
            role: ai-flow:agent
            repos: [d3mlabs/plans, d3mlabs/dev]
            hosts: { mac1: 1, JPSFF: 3 }
          reviewer:
            role: ai-flow:reviewer
            repos: [d3mlabs/dev]
            hosts: { mac1: 1 }
        ue-hosted:
          build-host:
            labels: [ue-hosted]
            visibility: all
            hosts: { JPSFF: 1 }
      d3mlabs/cellbound-3d:
        build-host:
          labels: [cellbound-3d]
          hosts: { JPSFF: 1 }
      hosts:
        mac1: {}
        JPSFF: { wsl_memory: 48GB }
        idle: {}
    YAML

    When
    plan = planner.plan(file, fleet: "d3mlabs/fleet", version: "2.4.0")

    Then "the generation is the fleet repo, its version and the one archive pin; every host is in the plan, families sorted, each " \
      "with its slots and the role resolved; a group unions its pools' selections and its roles' pins at the archive's repo " \
      "and series, and an inline group pins nothing"
    plan.generation == PLAN::Generation.new(fleet: "d3mlabs/fleet", version: "2.4.0", roles: { "ai-flow" => PLAN::RolePin.new(repo: "d3mlabs/ai-flow", version: "1.3.0") })
    agent_role = PLAN::Role.new(labels: AGENT_LABELS, confined: true, address: Dev::RunnerRole::Address.parse("ai-flow:agent@1.3.0"))
    plan.hosts == [
      PLAN::HostPlan.new(
        host: Dev::Fleet::Host.new(name: "JPSFF", wsl_memory_gib: 48),
        families: [
          PLAN::Family.new(id: id("d3mlabs/cellbound-3d:build-host"), slots: 1, role: PLAN::Role.new(labels: ["cellbound-3d"], confined: false)),
          PLAN::Family.new(id: id("d3mlabs:ai-flow:agent"), slots: 3, role: agent_role),
          PLAN::Family.new(id: id("d3mlabs:ue-hosted:build-host"), slots: 1, role: PLAN::Role.new(labels: ["ue-hosted"], confined: false)),
        ],
      ),
      PLAN::HostPlan.new(host: Dev::Fleet::Host.new(name: "idle"), families: []),
      PLAN::HostPlan.new(
        host: Dev::Fleet::Host.new(name: "mac1"),
        families: [
          PLAN::Family.new(id: id("d3mlabs:ai-flow:agent"), slots: 1, role: agent_role),
          PLAN::Family.new(
            id: id("d3mlabs:ai-flow:reviewer"), slots: 1,
            role: PLAN::Role.new(labels: ["ai-review"], confined: false, address: Dev::RunnerRole::Address.parse("ai-flow:reviewer@1.3.0")),
          ),
        ],
      ),
    ]
    plan.groups == [
      PLAN::Group.new(
        id: id("d3mlabs:ai-flow"),
        contract: Dev::RunnerGroupContract.new(
          name: "ai-flow", visibility: "selected",
          workflows: [
            "d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v1",
            "d3mlabs/ai-flow/.github/workflows/origin-firing.yml@refs/tags/v1",
          ],
        ),
        repos: ["d3mlabs/dev", "d3mlabs/plans"],
      ),
      PLAN::Group.new(id: id("d3mlabs:ue-hosted"), contract: Dev::RunnerGroupContract.new(name: "ue-hosted", visibility: "all"), repos: []),
    ]
  end

  test "the plan of a pools file is the same for a given lock however the file is ordered" do
    Given
    one = pools(<<~YAML)
      d3mlabs:
        ai-flow:
          agent: { role: ai-flow:agent, repos: [d3mlabs/plans, d3mlabs/dev], hosts: { mac1: 1, JPSFF: 3 } }
          reviewer: { role: ai-flow:reviewer, hosts: { mac1: 1 } }
      hosts: { mac1: {}, JPSFF: {} }
    YAML
    other = pools(<<~YAML)
      hosts: { JPSFF: {}, mac1: {} }
      d3mlabs:
        ai-flow:
          reviewer: { role: ai-flow:reviewer, hosts: { mac1: 1 } }
          agent: { role: ai-flow:agent, repos: [d3mlabs/dev, d3mlabs/plans], hosts: { JPSFF: 3, mac1: 1 } }
    YAML

    Expect
    planner.plan(one, fleet: "d3mlabs/fleet", version: "2.4.0").render == planner.plan(other, fleet: "d3mlabs/fleet", version: "2.4.0").render
  end

  test "a pinned role placed at a repo joins no group, and its pins stay the role's" do
    Given
    file = pools(<<~YAML)
      d3mlabs/dev:
        agent: { role: ai-flow:agent, hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML

    When
    plan = planner.plan(file, fleet: "d3mlabs/fleet", version: "1.0.0")

    Then
    plan.groups == []
    plan.hosts.first.families.first.role == PLAN::Role.new(labels: AGENT_LABELS, confined: true, address: Dev::RunnerRole::Address.parse("ai-flow:agent@1.3.0"))
  end

  test "a pool naming a role the pin's archive lacks is refused naming the pool and the line" do
    Given
    file = pools(<<~YAML)
      d3mlabs:
        ai-flow:
          agent: { role: ai-flow:agent, hosts: { JPSFF: 1 } }
          planner: { role: ai-flow:planner, hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML

    When
    planner.plan(file, fleet: "d3mlabs/fleet", version: "1.0.0")

    Then
    e = raises(Dev::Fleet::Planner::RoleUnreadableError)
    e.message == "pool d3mlabs:ai-flow:planner: `role: ai-flow:planner` — ai-flow's roles archive at v1.3.0 publishes no runner role 'planner'"
  end

  test "a pool naming a project the lock does not pin is refused the same way" do
    Given
    file = pools(<<~YAML)
      d3mlabs:
        tools:
          agent: { role: tools:agent, hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML

    When
    planner.plan(file, fleet: "d3mlabs/fleet", version: "1.0.0")

    Then
    e = raises(Dev::Fleet::Planner::RoleUnreadableError)
    e.message == "pool d3mlabs:tools:agent: `role: tools:agent` — the lock pins no gh release named tools (it pins: ai-flow)"
  end

  test "a pinned role pinning no workflow cannot sit in a runner group: a declared role's group is pinned" do
    Given
    file = pools(<<~YAML)
      d3mlabs:
        ue:
          builder: { role: ai-flow:builder, hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML

    When
    planner.plan(file, fleet: "d3mlabs/fleet", version: "1.0.0")

    Then
    e = raises(Dev::Fleet::Planner::RolePlacementError)
    e.message.start_with?("pool d3mlabs:ue:builder: `role: ai-flow:builder` — runner role 'builder' names group 'ue' but pins no workflows")
  end

  test "a public repo selected into a group no role pins to a workflow is refused at build, naming the pool whose line selects it" do
    Given "an inline group selecting a public and a private repo"
    file = pools(<<~YAML)
      d3mlabs:
        ue-hosted:
          build-host: { labels: [ue-hosted], repos: [d3mlabs/private-game, d3mlabs/dev], hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML

    When
    planner(public_repos: ["d3mlabs/dev"]).plan(file, fleet: "d3mlabs/fleet", version: "1.0.0")

    Then
    e = raises(Dev::Fleet::Planner::PublicRepoInUnpinnedGroupError)
    e.message == "group d3mlabs:ue-hosted: d3mlabs/dev is public and no role in the group pins a workflow — an approved fork PR's " \
      "YAML could land on its runners. Give the group a `role:` that declares `workflows:`, or drop d3mlabs/dev from `repos:` of " \
      "pool d3mlabs:ue-hosted:build-host"
  end

  test "GitHub is asked only for repos in an unpinned group: a pinned group's selection and an unselected group ask nothing" do
    Given
    visibility = TableVisibility.new(["d3mlabs/dev"])
    file = pools(<<~YAML)
      d3mlabs:
        ai-flow:
          agent: { role: ai-flow:agent, repos: [d3mlabs/dev], hosts: { JPSFF: 1 } }
        ue-hosted:
          build-host: { labels: [ue-hosted], repos: [d3mlabs/private-game], hosts: { JPSFF: 1 } }
        ue-open:
          build-host: { labels: [ue-open], visibility: all, hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML

    When
    plan = Dev::Fleet::Planner.new(roles: roles, repositories: visibility).plan(file, fleet: "d3mlabs/fleet", version: "1.0.0")

    Then
    visibility.asked == ["d3mlabs/private-game"]
    plan.groups.map { |group| group.id.to_s } == ["d3mlabs:ai-flow", "d3mlabs:ue-hosted", "d3mlabs:ue-open"]
  end
end
