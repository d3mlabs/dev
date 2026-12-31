# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/inventory"
require "support/fleet_fixtures"

# The fleet's inventory as the deploy record carries it (dev#1085): one
# pool per family across the hosts with the reach its group gives it,
# the facts written and read back whole, which pools serve a repo, and
# each shape of a record that is no inventory.
transform!(RSpock::AST::Transformation)
class Dev::Fleet::InventoryTest < Minitest::Test
  include FleetFixtures

  INVENTORY = Dev::Fleet::Inventory

  # A plan over two hosts sharing the agent family, one also a lane.
  def two_host_plan(groups: [agent_group])
    PLAN.new(
      generation: PLAN::Generation.new(fleet: FLEET, version: GENERATION, roles: { "ai-flow" => PLAN::RolePin.new(repo: "d3mlabs/ai-flow", version: "1.3.0") }),
      hosts: [
        PLAN::HostPlan.new(host: Dev::Fleet::Host.new(name: "mac1"), families: [agent_family(2), lane_family]),
        PLAN::HostPlan.new(host: Dev::Fleet::Host.new(name: "mac2"), families: [agent_family(1)]),
      ],
      groups: groups,
    )
  end

  test "a plan's inventory is one pool per family id across the hosts: an org family reaches what its group selects, a lane its one repo" do
    When
    inventory = INVENTORY.of(two_host_plan)

    Then
    inventory.fleet == FLEET
    inventory.generation == GENERATION
    inventory.owner == "d3mlabs"
    inventory.to_s == "d3mlabs/fleet@2.4.0"
    inventory.pools == [
      INVENTORY::Pool.new(id: id("d3mlabs/cellbound-3d:build-host"), labels: ["cellbound-3d"], visibility: "selected", repos: ["d3mlabs/cellbound-3d"]),
      INVENTORY::Pool.new(id: id("d3mlabs:ai-flow:agent"), labels: AGENT_LABELS, visibility: "selected", repos: ["d3mlabs/dev", "d3mlabs/plans"]),
    ]
  end

  test "an open group's pool reaches every repo of the org; a selected one those it lists, compared as GitHub does, case-blind" do
    Given
    open = INVENTORY.of(two_host_plan(groups: [agent_group_with(visibility: Dev::RunnerGroupContract::ALL, repos: [])]))
    selected = INVENTORY.of(two_host_plan)

    Expect
    open.serving("d3mlabs/anything").map { |pool| pool.id.to_s } == ["d3mlabs:ai-flow:agent"]
    open.serving("D3MLabs/cellbound-3d").map { |pool| pool.id.to_s } == ["d3mlabs/cellbound-3d:build-host", "d3mlabs:ai-flow:agent"]
    open.serving("JPDuchesne/snappy") == []
    selected.serving("d3mlabs/Dev").map { |pool| pool.id.to_s } == ["d3mlabs:ai-flow:agent"]
    selected.serving("d3mlabs/anything") == []
  end

  test "a pool answers for its labels case-blind and names itself with them" do
    Given
    pool = INVENTORY.of(two_host_plan).pools.last

    Expect
    pool.serves_label?("AI-Ask")
    !pool.serves_label?("cellbound-3d")
    pool.to_s == "d3mlabs:ai-flow:agent (ai-ask, ai-edit)"
  end

  test "the facts round-trip: what the publisher writes, the lint reads back equal" do
    Given
    inventory = INVENTORY.of(two_host_plan)

    When
    facts = inventory.to_facts

    Then
    facts == {
      "fleet" => FLEET, "generation" => GENERATION,
      "pools" => agent_pools_fact.merge("d3mlabs/cellbound-3d:build-host" => { "labels" => ["cellbound-3d"], "visibility" => "selected", "repos" => ["d3mlabs/cellbound-3d"] }),
    }
    INVENTORY.from_facts(facts) == inventory
    INVENTORY.carried_by?(facts)
    !INVENTORY.carried_by?("fleet" => FLEET, "generation" => GENERATION, "hosts" => {})
  end

  test "a record whose pools name a family the plan's group does not declare is not a fleet plan" do
    When
    INVENTORY.of(two_host_plan(groups: []))

    Then
    e = raises Dev::Fleet::Plan::MalformedPlanError
    e.message == "not a fleet plan: family d3mlabs:ai-flow:agent sits in group d3mlabs:ai-flow, which the plan does not declare"
  end

  test "facts that are no inventory refuse naming what is off: #{facts.inspect}" do
    When
    INVENTORY.from_facts(facts)

    Then
    e = raises INVENTORY::MalformedFactsError
    e.message == message

    Where
    facts | message
    { "fleet" => "d3mlabs/fleet", "generation" => "2.4.0" } | "the deploy record's `pools` is nil, expected a mapping"
    { "fleet" => "d3mlabs/fleet", "generation" => 2, "pools" => {} } | "the deploy record's `generation` is 2, expected a string"
    { "fleet" => "d3mlabs/fleet", "generation" => "2.4.0", "pools" => { "d3mlabs:ai-flow:agent" => "x" } } | "pool d3mlabs:ai-flow:agent is \"x\", expected a mapping"
    { "fleet" => "d3mlabs/fleet", "generation" => "2.4.0", "pools" => { "d3mlabs:ai-flow:agent" => { "labels" => ["a"], "visibility" => "some", "repos" => [] } } } | "pool d3mlabs:ai-flow:agent has visibility \"some\""
    { "fleet" => "d3mlabs/fleet", "generation" => "2.4.0", "pools" => { "d3mlabs:ai-flow:agent" => { "labels" => [1], "visibility" => "all", "repos" => [] } } } | "the deploy record's `labels` lists something other than strings: [1]"
    { "fleet" => "d3mlabs/fleet", "generation" => "2.4.0", "pools" => { "d3mlabs:ai-flow:agent" => { "labels" => [], "visibility" => "all" } } } | "the deploy record's `repos` is nil, expected a list"
    { "fleet" => "d3mlabs/fleet", "generation" => "2.4.0", "pools" => { "d3mlabs:ai-flow" => { "labels" => [], "visibility" => "all", "repos" => [] } } } | "pool d3mlabs:ai-flow names a group, not a family (d3mlabs:ai-flow:agent)"
    { "fleet" => "d3mlabs/fleet", "generation" => "2.4.0", "pools" => { "d3mlabs:ai-flow:agent:x" => { "labels" => [], "visibility" => "all", "repos" => [] } } } | "\"d3mlabs:ai-flow:agent:x\" is not a family id — the segment after the role is the slot's ordinal, not \"x\""
  end

  private

  # @return [Dev::Fleet::Plan::Group] the agent group at another visibility
  def agent_group_with(visibility:, repos:)
    PLAN::Group.new(id: id("d3mlabs:ai-flow"), contract: Dev::RunnerGroupContract.new(name: "ai-flow", workflows: [AGENT_PIN], visibility: visibility), repos: repos)
  end
end
