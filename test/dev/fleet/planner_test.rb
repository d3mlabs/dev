# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/host"
require "dev/fleet/pinned_project"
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
  DEV = Dev::Fleet::PinnedProject.new(name: "dev", repo: "d3mlabs/dev", version: "0.9.52")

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

    def pinned(project)
      raise UnpinnedProjectError, "the lock pins no gh release named #{project} (it pins: #{@project})" unless project == @project

      Dev::Fleet::PinnedProject.new(name: @project, repo: @repo, version: @version)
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
    Dev::RunnerRole::Declaration.new(name: "agent", labels: AGENT_LABELS, confinement: Dev::RunnerRole::Confinement::CONFINED)
  end

  def reviewer
    Dev::RunnerRole::Declaration.new(name: "reviewer", labels: ["ai-review"])
  end

  def roles(**declarations)
    TableRoles.new({ "agent" => agent, "reviewer" => reviewer }.merge(declarations))
  end

  def planner(roles: self.roles, public_repos: [], dev: DEV)
    Dev::Fleet::Planner.new(roles: roles, repositories: TableVisibility.new(public_repos), dev: dev)
  end

  def pools(text)
    Dev::Fleet::PoolsParser.new.parse(text, owner: "d3mlabs")
  end

  def id(text)
    Dev::RunnerFamily::Id.parse(text)
  end

  test "the plan joins each pool with its role, pinned roles read from the archive and inline ones build hosts; a group's pins are its `workflows:` at each project's series" do
    Given
    file = pools(<<~YAML)
      d3mlabs:
        ai-flow:
          workflows:
            - ai-flow: .github/workflows/origin-firing.yml
            - ai-flow: .github/workflows/ai-commands.yml
            - dev: .github/workflows/dev-plan-body.yml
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
      "with its slots and the role resolved; a group unions its pools' selections and pins its admitted workflows at the lock's " \
      "series for ai-flow and the running dev's for dev, sorted; a group admitting nothing pins nothing"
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
            "d3mlabs/dev/.github/workflows/dev-plan-body.yml@refs/tags/v0",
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
          workflows: [{ ai-flow: .github/workflows/ai-commands.yml }, { dev: .github/workflows/dev-plan-body.yml }]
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
          workflows: [{ dev: .github/workflows/dev-plan-body.yml }, { ai-flow: .github/workflows/ai-commands.yml }]
    YAML

    Expect
    planner.plan(one, fleet: "d3mlabs/fleet", version: "2.4.0").render == planner.plan(other, fleet: "d3mlabs/fleet", version: "2.4.0").render
  end

  test "a group's pins follow the lock: the same pools file at ai-flow 2.1.0 and dev 1.0.0 pins v2 and v1" do
    Given
    file = pools(<<~YAML)
      d3mlabs:
        ai-flow:
          workflows: [{ ai-flow: .github/workflows/ai-commands.yml }, { dev: .github/workflows/dev-plan-body.yml }]
          agent: { role: ai-flow:agent, hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML
    roles = TableRoles.new({ "agent" => agent }, version: "2.1.0")
    dev = Dev::Fleet::PinnedProject.new(name: "dev", repo: "d3mlabs/dev", version: "1.0.0")

    When
    plan = planner(roles: roles, dev: dev).plan(file, fleet: "d3mlabs/fleet", version: "1.0.0")

    Then
    plan.groups.first.contract.workflows == [
      "d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v2",
      "d3mlabs/dev/.github/workflows/dev-plan-body.yml@refs/tags/v1",
    ]
  end

  # dev#1217: dev's builtin agent is named by the pool, its labels the
  # pool's; the archive is never asked for it.
  test "a pool of dev's builtin agent resolves to the confined agent with the pool's labels, in the pool's group pinning nothing, with no archive read — #{where}" do
    Given "a role source that refuses every read"
    unread = Class.new(Dev::Fleet::RoleSource) do
      def read(address)
        raise "the archive was read for #{address}"
      end
    end.new
    file = pools(text)

    When
    plan = planner(roles: unread).plan(file, fleet: "d3mlabs/fleet", version: "2.4.0")

    Then
    plan.generation.roles == {}
    plan.hosts.first.families == [PLAN::Family.new(id: id(family), slots: 2, role: PLAN::Role.new(labels: %w[ai-build ai-ask], confined: true))]
    plan.hosts.first.families.first.builtin == "agent"
    plan.groups == groups

    Where
    where             | text                                                                                                                                           | family                 | groups
    "at a repo"       | "d3mlabs/dev: { agent: { role: agent, labels: [ai-build, ai-ask], hosts: { JPSFF: 2 } } }\nhosts: { JPSFF: {} }"                               | "d3mlabs/dev:agent"    | []
    "in an org group" | "d3mlabs: { agents: { agent: { role: agent, labels: [ai-build, ai-ask], repos: [d3mlabs/dev], hosts: { JPSFF: 2 } } } }\nhosts: { JPSFF: {} }" | "d3mlabs:agents:agent" | [PLAN::Group.new(id: Dev::RunnerFamily::Id.parse("d3mlabs:agents"), contract: Dev::RunnerGroupContract.new(name: "agents", visibility: "selected"), repos: ["d3mlabs/dev"])]
  end

  test "a pinned role placed at a repo joins no group" do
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

  test "a `workflows:` entry naming a project the lock does not pin is refused at build, naming the line and the manifest" do
    Given
    file = pools(<<~YAML)
      d3mlabs:
        ai-flow:
          workflows: [{ ai-flow: .github/workflows/ai-commands.yml }, { tools: .github/workflows/build.yml }]
          agent: { role: ai-flow:agent, hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML

    When
    planner.plan(file, fleet: "d3mlabs/fleet", version: "1.0.0")

    Then
    e = raises(Dev::Fleet::Planner::UnpinnedWorkflowProjectError)
    e.message == "group d3mlabs:ai-flow: `workflows: - tools: .github/workflows/build.yml` names tools, and the lock pins no gh " \
      "release named tools (it pins: ai-flow) — a group admits workflows of a project the fleet pins in dependencies.rb " \
      "(`gh \"<owner>/tools\", \"^1\"`), or of dev (the dev building the plan)"
  end

  test "a `workflows:` entry of a project pinned at no version is refused at build, naming the line" do
    Given "a lock pinning ai-flow at a branch"
    file = pools(<<~YAML)
      d3mlabs:
        ai-flow:
          workflows: [{ ai-flow: .github/workflows/ai-commands.yml }]
          agent: { role: ai-flow:agent, hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML
    roles = TableRoles.new({ "agent" => agent }, version: "main")

    When
    planner(roles: roles).plan(file, fleet: "d3mlabs/fleet", version: "1.0.0")

    Then
    e = raises(Dev::Fleet::Planner::WorkflowProjectNoSeriesError)
    e.message == "group d3mlabs:ai-flow: `workflows: - ai-flow: .github/workflows/ai-commands.yml` — ai-flow is pinned at \"main\", " \
      "which is not a version — a workflow's ref is the series tag (v<major>) of the project's pinned version, and \"main\" " \
      "belongs to no series"
  end

  test "a public repo selected into a group admitting no workflow is refused at build, naming the pool whose line selects it" do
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
    e.message == "group d3mlabs:ue-hosted: d3mlabs/dev is public and the group admits no workflow — an approved fork PR's " \
      "YAML could land on its runners. Give the group a `workflows:` naming the workflows that may use it, or drop d3mlabs/dev " \
      "from `repos:` of pool d3mlabs:ue-hosted:build-host"
  end

  test "GitHub is asked only for repos in an unpinned group: a pinned group's selection and an unselected group ask nothing" do
    Given
    visibility = TableVisibility.new(["d3mlabs/dev"])
    file = pools(<<~YAML)
      d3mlabs:
        ai-flow:
          workflows: [{ ai-flow: .github/workflows/ai-commands.yml }]
          agent: { role: ai-flow:agent, repos: [d3mlabs/dev], hosts: { JPSFF: 1 } }
        ue-hosted:
          build-host: { labels: [ue-hosted], repos: [d3mlabs/private-game], hosts: { JPSFF: 1 } }
        ue-open:
          build-host: { labels: [ue-open], visibility: all, hosts: { JPSFF: 1 } }
      hosts: { JPSFF: {} }
    YAML

    When
    plan = Dev::Fleet::Planner.new(roles: roles, repositories: visibility, dev: DEV).plan(file, fleet: "d3mlabs/fleet", version: "1.0.0")

    Then
    visibility.asked == ["d3mlabs/private-game"]
    plan.groups.map { |group| group.id.to_s } == ["d3mlabs:ai-flow", "d3mlabs:ue-hosted", "d3mlabs:ue-open"]
  end
end
