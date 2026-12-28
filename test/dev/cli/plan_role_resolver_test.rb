# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/fleet_fixtures"
require "dev/cli/plan_role_resolver"
require "dev/cli/role_address_loader"
require "dev/runner_group_contract"
require "dev/runner_role"

transform!(RSpock::AST::Transformation)
class Dev::Cli::PlanRoleResolverTest < Minitest::Test
  include FleetFixtures

  RESOLVER = Dev::Cli::PlanRoleResolver

  # The base's loader, which a plan's role never reaches.
  class UnreachedLoader < Dev::Cli::RoleAddressLoader
    attr_reader :loads

    def initialize(answer: nil)
      super()
      @answer = answer
      @loads = []
    end

    def load(address)
      @loads << address
      @answer || raise("#{address} was read from GitHub")
    end
  end

  NO_CHECKOUT = -> { raise "the checkout's repo was asked for" }
  NO_LOCK = ->(root) { raise "the lock at #{root} was asked for" }

  def resolver(plan = fleet_plan, family: plan.hosts.first.families.first, loader: UnreachedLoader.new)
    RESOLVER.new(plan: plan, family: family, loader: loader, lock_reader: NO_LOCK)
  end

  test "the family's pinned address resolves from the plan — #{spelled}: the role bound to the pin's repo at the pin's version, in the family's group as the plan pins it" do
    Given
    loader = UnreachedLoader.new

    When
    resolution = resolver(loader: loader).public_send(verb, spelled, project: nil, checkout_repo: NO_CHECKOUT)

    Then "the role as register binds it"
    role = resolution.role
    role.name == "agent"
    role.labels == AGENT_LABELS
    role.confined?
    role.org_scoped?
    role.group == Dev::RunnerGroupContract.new(name: "ai-flow", workflows: [AGENT_PIN])
    role.address == Dev::RunnerRole::Address::AtRepo.new(repo: "d3mlabs/ai-flow", name: "agent")
    role.version == "1.3.0"
    # the resolution keeps the pinned address for the record, at the pin's version
    resolution.address == Dev::RunnerRole::Address.parse("ai-flow:agent@1.3.0")
    resolution.address.without_ref == Dev::RunnerRole::Address.parse("ai-flow:agent")
    resolution.ref == "1.3.0"
    resolution.version == "1.3.0"
    loader.loads == []

    Where
    verb        | spelled
    :resolve    | "ai-flow:agent"
    :resolve    | "ai-flow:agent@1.3.0"
    :declaring  | "ai-flow:agent"
    :declaring  | "ai-flow:agent@1.3.0"
  end

  test "a repo-scoped family's role joins no group: the lane in the role's shape" do
    Given "the agent pinned at a repo's own lane"
    lane = PLAN::Family.new(id: id("d3mlabs/cellbound-3d:agent"), slots: 1, role: agent_role)
    plan = fleet_plan(families: [lane], groups: [])

    When
    resolution = resolver(plan, family: lane).resolve("ai-flow:agent", project: nil, checkout_repo: NO_CHECKOUT)

    Then
    resolution.role.group.nil?
    !resolution.role.org_scoped?
    resolution.role.address == Dev::RunnerRole::Address::AtRepo.new(repo: "d3mlabs/ai-flow", name: "agent")
  end

  test "an unconfined role in the plan binds unconfined" do
    Given
    family = agent_family(1, role: agent_role(confined: false))

    When
    resolution = resolver(fleet_plan(families: [family]), family: family).resolve("ai-flow:agent", project: nil, checkout_repo: NO_CHECKOUT)

    Then
    !resolution.role.confined?
  end

  test "a pinned address that is not the family's role is refused: #{spelled}" do
    When
    resolver.resolve(spelled, project: nil, checkout_repo: NO_CHECKOUT)

    Then
    e = raises(RESOLVER::NotTheFamilysRoleError)
    e.message == message

    Where
    spelled                  | message
    "ai-flow:orchestrator"   | "--role ai-flow:orchestrator is not d3mlabs:ai-flow:agent's role — the plan reads ai-flow:agent@1.3.0 there"
    "other:agent"            | "--role other:agent is not d3mlabs:ai-flow:agent's role — the plan reads ai-flow:agent@1.3.0 there"
    "ai-flow:agent@1.2.0"    | "--role ai-flow:agent@1.2.0 names a version d3mlabs/fleet@2.4.0's plan does not pin — d3mlabs:ai-flow:agent reads ai-flow:agent at 1.3.0"
  end

  test "a pinned address for a builtin's family is refused naming the builtin and the pool's labels — #{which}" do
    Given
    family = PLAN::Family.new(id: id(family_id), slots: 1, role: PLAN::Role.new(labels: labels, confined: confined))
    plan = fleet_plan(families: [family], groups: [])

    When
    resolver(plan, family: family).resolve("ai-flow:agent", project: nil, checkout_repo: NO_CHECKOUT)

    Then
    e = raises(RESOLVER::NotTheFamilysRoleError)
    e.message == message

    Where
    which          | family_id                         | labels                 | confined | message
    "a build host" | "d3mlabs/cellbound-3d:build-host" | ["cellbound-3d"]       | false    | "--role ai-flow:agent is not d3mlabs/cellbound-3d:build-host's role — the plan reads dev's builtin build-host (labels cellbound-3d) there"
    "dev's agent"  | "d3mlabs:agents:agent"            | ["ai-build", "ai-ask"] | true     | "--role ai-flow:agent is not d3mlabs:agents:agent's role — the plan reads dev's builtin agent (labels ai-build,ai-ask) there"
  end

  test "a plan pinning no archive for the role's project, or listing no group for an org family, is a dev wiring bug and says so" do
    Given "a plan whose generation pins nothing, and one whose groups lack the family's"
    unpinned = PLAN.new(
      generation: PLAN::Generation.new(fleet: FLEET, version: GENERATION, roles: {}),
      hosts: [PLAN::HostPlan.new(host: Dev::Fleet::Host.new(name: HOST), families: [agent_family(1)])], groups: [agent_group],
    )
    ungrouped = fleet_plan(families: [agent_family(1)], groups: [])

    When
    no_pin = begin
      resolver(unpinned).resolve("ai-flow:agent", project: nil, checkout_repo: NO_CHECKOUT)
    rescue RESOLVER::IncompletePlanError => e
      e
    end
    no_group = begin
      resolver(ungrouped).resolve("ai-flow:agent", project: nil, checkout_repo: NO_CHECKOUT)
    rescue RESOLVER::IncompletePlanError => e
      e
    end

    Then
    no_pin.message == "d3mlabs/fleet@2.4.0's plan pins no roles archive for ai-flow, yet d3mlabs:ai-flow:agent reads its role from one"
    no_group.message == "d3mlabs/fleet@2.4.0's plan lists no group d3mlabs:ai-flow, yet d3mlabs:ai-flow:agent sits in it"
  end

  test "every other spelling is the base's: a repo-form address is read at its address, a bare name outside a checkout is refused as undeclared, a builtin's as the builtin" do
    Given
    addressed = Dev::RunnerRole::AddressedDeclaration.new(
      address: Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent"), repo: "d3mlabs/ai-flow", ref: "v1", version: "1.3.0",
      declaration: Dev::RunnerRole::Declaration.new(name: "agent", labels: AGENT_LABELS, group: "ai-flow"),
    )
    loader = UnreachedLoader.new(answer: addressed)

    When
    by_address = resolver(loader: loader).resolve("d3mlabs/ai-flow:agent", project: nil, checkout_repo: NO_CHECKOUT)
    undeclared = begin
      resolver(loader: loader).resolve("orchestrator", project: nil, checkout_repo: NO_CHECKOUT)
    rescue Dev::Cli::RoleResolver::UndeclaredRoleError => e
      e
    end
    builtin = begin
      resolver(loader: loader).resolve("agent", project: nil, checkout_repo: NO_CHECKOUT)
    rescue Dev::Cli::RoleResolver::BuiltinRoleError => e
      e
    end

    Then
    loader.loads == [Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")]
    by_address.address == Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
    by_address.version == "1.3.0"
    undeclared.is_a?(Dev::Cli::RoleResolver::UndeclaredRoleError)
    builtin.is_a?(Dev::Cli::RoleResolver::BuiltinRoleError)
  end
end
