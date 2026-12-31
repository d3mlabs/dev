# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/fleet_fixtures"
require "dev/fleet/diff"
require "dev/fleet/enrolled"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::DiffTest < Minitest::Test
  include FleetFixtures

  DIFF = Dev::Fleet::Diff

  # @param slots [Array<Dev::Fleet::Enrolled::Slot>]
  # @param groups [Hash{Dev::RunnerFamily::Id => Dev::Fleet::Enrolled::Group, nil}]
  # @return [Dev::Fleet::Diff] the plan against `box` holding the slots
  def diff(plan, slots, groups: { id("d3mlabs:ai-flow") => github_agent_group }, host: HOST, operator: nil)
    DIFF.between(plan: plan, host: host, enrolled: Dev::Fleet::Enrolled.of(slots), groups: groups, operator: operator)
  end

  # --- the fleet's management slot (dev#1208) -------------------------------

  test "the management slot enrolled as the plan reads it is this deploy's hands: no transition, the diff otherwise empty" do
    Given
    slots = [enrolled_management_slot, enrolled_agent_slot(1, registration: agent_registration(fleet: FLEET, generation: GENERATION))]

    When
    result = diff(fleet_plan(families: [agent_family(1)]), slots, operator: "jpd")

    Then
    result.management == DIFF::ManagementSlot.new(management: Dev::Fleet::Management.new(fleet: FLEET), host: HOST, state: DIFF::ManagementSlot::State::Enrolled, name: "box-fleet")
    result.management.present?
    result.management.id == id("d3mlabs/fleet:fleet:1")
    result.management.to_s == "management slot d3mlabs/fleet:fleet:1 (box-fleet) — this deploy's hands"
    result.retires == [] && result.enrolls == [] && result.amends == []
    result.empty?
  end

  test "no management slot on the host is said with the join to run there, then the deploy; the rest of the diff stands" do
    When
    result = diff(fleet_plan(families: [agent_family(2)]), [])

    Then
    result.management.state == DIFF::ManagementSlot::State::Absent
    !result.management.present?
    result.management.to_s == "no management slot for d3mlabs/fleet — `dev runner join d3mlabs/fleet` on box, then deploy"
    result.enrolls.map(&:id) == [id("d3mlabs:ai-flow:agent")]
  end

  test "a management slot behind its plan names what differs and `join` by hand, applying the rest — #{what}" do
    When
    result = diff(fleet_plan(families: [agent_family(2)]), [enrolled_management_slot(labels: labels, owner: owner)], operator: "jpd")

    Then
    result.management.state == DIFF::ManagementSlot::State::Behind
    result.management.behind == behind
    result.management.to_s == "management slot d3mlabs/fleet:fleet:1 behind (#{behind.join("; ")}) — `dev runner join d3mlabs/fleet` on box by hand; applying the rest"
    result.enrolls.map(&:id) == [id("d3mlabs:ai-flow:agent")]

    Where
    what                     | labels                       | owner    | behind
    "a stale host label"     | ["fleet", "host-old-box"]    | "jpd"    | ["labels fleet,host-old-box, not fleet,host-box"]
    "the fleet label gone"   | ["host-box"]                 | "jpd"    | ["labels host-box, not fleet,host-box"]
    "not listed at GitHub"   | nil                          | "jpd"    | ["not listed at d3mlabs/fleet"]
    "another user's service" | ["fleet", "host-box"]        | "runner" | ["user runner, not jpd"]
    "both"                   | ["host-box"]                 | "runner" | ["labels host-box, not fleet,host-box", "user runner, not jpd"]
  end

  test "the management slot is never a retire, however the plan reads — a host declaring no families included; an undeclared host has no management line" do
    Given
    slots = [enrolled_management_slot, enrolled_lane_slot]

    When
    declared = diff(fleet_plan(families: [], groups: []), slots)
    undeclared = diff(fleet_plan, slots, host: "elsewhere")

    Then
    declared.retires.map(&:id) == [id("d3mlabs/cellbound-3d:build-host")]
    declared.management.state == DIFF::ManagementSlot::State::Enrolled
    undeclared.management.nil?
    undeclared.retires == []
  end

  test "the slot's labels are compared as a set; with no operator given the service's user is not held against it" do
    When
    result = diff(fleet_plan(families: []), [enrolled_management_slot(labels: ["host-box", "fleet"], owner: "runner")])

    Then
    result.management.state == DIFF::ManagementSlot::State::Enrolled
  end

  test "a host the plan does not declare has no diff: the fact is reported, nothing is enrolled, amended or retired" do
    When
    result = diff(fleet_plan, [enrolled_agent_slot(1)], host: "elsewhere")

    Then
    !result.host_declared?
    result.host == "elsewhere"
    result.generation.to_s == "d3mlabs/fleet@2.4.0"
    result.enrolls == [] && result.amends == [] && result.retires == [] && result.groups == []
    result.empty?
  end

  test "a family the plan declares and nothing here holds is an enroll, naming the slots and the role" do
    When
    result = diff(fleet_plan(families: [agent_family(3)]), [])

    Then
    result.enrolls.map(&:id) == [id("d3mlabs:ai-flow:agent")]
    result.enrolls.first.to_s == "enroll d3mlabs:ai-flow:agent: 3 slots, role ai-flow:agent@1.3.0, confined"
    result.amends == [] && result.retires == []
    result.ids == [id("d3mlabs:ai-flow:agent")]
  end

  test "an enroll of a builtin's family spells the builtin as the pool does: labels alone for a build host, `role agent` with its labels — #{which}" do
    Given
    family = PLAN::Family.new(id: id(family_id), slots: 2, role: PLAN::Role.new(labels: labels, confined: confined))

    When
    result = diff(fleet_plan(families: [family], groups: []), [])

    Then
    result.enrolls.first.to_s == said

    Where
    which           | family_id                         | labels                 | confined | said
    "a build host"  | "d3mlabs/cellbound-3d:build-host" | ["cellbound-3d"]       | false    | "enroll d3mlabs/cellbound-3d:build-host: 2 slots, labels cellbound-3d"
    "dev's agent"   | "d3mlabs:agents:agent"            | ["ai-build", "ai-ask"] | true     | "enroll d3mlabs:agents:agent: 2 slots, role agent, labels ai-build,ai-ask, confined"
  end

  test "a family of the fleet owner's scope that the plan does not declare is a retire, every slot named — held by no fleet, it is adopted by the first deploy" do
    When
    result = diff(fleet_plan(families: [agent_family(1)]), [enrolled_agent_slot(1), enrolled_lane_slot])

    Then
    result.retires.map(&:id) == [id("d3mlabs/cellbound-3d:build-host")]
    result.retires.first.slots == [DIFF::Slot.new(id: id("d3mlabs/cellbound-3d:build-host:1"), name: "box", dir: "/home/runner/actions-runner-cellbound-3d", enrolled: true)]
    result.retires.first.to_s == "retire d3mlabs/cellbound-3d:build-host: 1 slot (box)"
    result.another_owners == []
  end

  test "a family of another owner's scope is out of the diff: neither retired nor amended, named once as that owner's" do
    Given "the agent as declared, and JPDuchesne/snappy's build host enrolled by hand beside it"
    slots = [enrolled_agent_slot(1, registration: agent_registration(fleet: FLEET, generation: GENERATION)), enrolled_snappy_slot]

    When
    result = diff(fleet_plan(families: [agent_family(1)]), slots)

    Then
    result.retires == [] && result.amends == [] && result.enrolls == []
    result.another_owners == [DIFF::AnotherOwners.new(id: id("JPDuchesne/snappy:build-host"))]
    result.another_owners.first.owner == "JPDuchesne"
    result.another_owners.first.to_s == "JPDuchesne/snappy:build-host — JPDuchesne's, not this fleet's"
    result.ids == []
    result.unchanged == [id("d3mlabs:ai-flow:agent")]
    result.empty?
  end

  test "a family stamped by the fleet is retired whatever its scope: the fleet once placed it, and the plan dropped it" do
    Given "snappy's build host, held by d3mlabs/fleet at an earlier generation"
    slots = [enrolled_snappy_slot(registration: snappy_registration(fleet: FLEET, generation: "2.3.0"))]

    When
    result = diff(fleet_plan(families: [agent_family(1)]), slots)

    Then
    result.retires.map(&:id) == [id("JPDuchesne/snappy:build-host")]
    result.another_owners == []
  end

  test "a family held by another owner's fleet is that fleet's, not this one's" do
    Given
    slots = [enrolled_snappy_slot(registration: snappy_registration(fleet: "JPDuchesne/fleet", generation: "0.3.0"))]

    When
    result = diff(fleet_plan(families: [agent_family(1)]), slots)

    Then
    result.retires == []
    result.another_owners.map(&:id) == [id("JPDuchesne/snappy:build-host")]
  end

  test "the owner is compared as GitHub reads it, case-blind: #{which} spelled #{family_id} is the fleet's" do
    Given
    slot = Dev::Fleet::Enrolled::Slot.new(id: id("#{family_id}:1"), name: "box", dir: "/home/runner/actions-runner-x", scope: id(family_id).scope,
      registration: lane_registration, labels: ["x"])

    When
    result = diff(fleet_plan(families: [agent_family(1)]), [slot])

    Then
    result.retires.map(&:id) == [id(family_id)]
    result.another_owners == []

    Where
    which           | family_id
    "a repo's lane" | "D3MLabs/cellbound-3d:build-host"
    "an org's pool" | "D3MLABS:ue-hosted:build-host"
  end

  test "a family matching the plan in every respect but the record's generation is an amend that re-enrolls nothing: the record gains the generation" do
    Given "two slots registered by hand (no fleet), the plan declaring two"
    slots = [enrolled_agent_slot(1), enrolled_agent_slot(2)]

    When
    result = diff(fleet_plan(families: [agent_family(2)]), slots)

    Then
    result.amends.length == 1
    amend = result.amends.first
    !amend.re_enrolls?
    amend.changes == []
    amend.kept.map(&:number) == [1, 2]
    amend.added == [] && amend.dropped == []
    amend.stamp == "record no fleet → d3mlabs/fleet@2.4.0"
    amend.to_s == "amend d3mlabs:ai-flow:agent in place: record no fleet → d3mlabs/fleet@2.4.0"
    result.unchanged == []
  end

  test "a family stamped at an earlier generation says which it came from" do
    Given
    slots = [enrolled_agent_slot(1, registration: agent_registration(fleet: FLEET, generation: "2.3.0"))]

    When
    result = diff(fleet_plan(families: [agent_family(1)]), slots)

    Then
    result.amends.first.stamp == "record d3mlabs/fleet@2.3.0 → d3mlabs/fleet@2.4.0"
  end

  test "a family stamped at this generation and matching the plan is unchanged; the diff is empty" do
    Given
    slots = [enrolled_agent_slot(1, registration: agent_registration(fleet: FLEET, generation: GENERATION))]

    When
    result = diff(fleet_plan(families: [agent_family(1)]), slots)

    Then
    result.unchanged == [id("d3mlabs:ai-flow:agent")]
    result.amends == []
    result.empty?
  end

  test "the plan growing a family adds slots named and placed beside the enrolled ones; shrinking it drops the highest ordinals" do
    Given "slots 1 and 2 stamped at this generation"
    held = agent_registration(fleet: FLEET, generation: GENERATION)
    slots = [enrolled_agent_slot(1, registration: held), enrolled_agent_slot(2, registration: held)]

    When
    grown = diff(fleet_plan(families: [agent_family(3)]), slots)
    shrunk = diff(fleet_plan(families: [agent_family(1)]), slots)

    Then "the added slot is slot 3, named and placed from its siblings, not yet enrolled"
    grown.amends.first.added == [DIFF::Slot.new(id: id("d3mlabs:ai-flow:agent:3"), name: "box-agent-3", dir: "/home/runner/actions-runner-agent-3", enrolled: false)]
    grown.amends.first.kept.map(&:number) == [1, 2]
    !grown.amends.first.re_enrolls?
    grown.amends.first.to_s == "amend d3mlabs:ai-flow:agent in place: slots 2 → 3"
    # the dropped slot is slot 2, as enrolled
    shrunk.amends.first.dropped.map(&:number) == [2]
    shrunk.amends.first.dropped.first.enrolled
    shrunk.amends.first.kept.map(&:number) == [1]
    shrunk.amends.first.to_s == "amend d3mlabs:ai-flow:agent in place: slots 2 → 1"
  end

  test "what moved under the kept slots is phrased: the role's version, the labels, the confinement" do
    Given "a slot registered at 1.2.0 with yesterday's labels, unconfined; the plan at 1.3.0, confined"
    slots = [enrolled_agent_slot(1, registration: agent_registration(version: "1.2.0", confined_as: nil), labels: ["ai-ask"])]

    When
    result = diff(fleet_plan(families: [agent_family(1)]), slots)

    Then
    amend = result.amends.first
    amend.re_enrolls?
    amend.changes == [
      "role ai-flow:agent@1.2.0 → ai-flow:agent@1.3.0",
      "labels ai-ask → ai-ask,ai-edit",
      "now confined (as ai-agent)",
    ]
    amend.to_s == "amend d3mlabs:ai-flow:agent in place: role ai-flow:agent@1.2.0 → ai-flow:agent@1.3.0; labels ai-ask → ai-ask,ai-edit; " \
      "now confined (as ai-agent); record no fleet → d3mlabs/fleet@2.4.0"
  end

  test "a group as GitHub holds it is reported, never written: selection drift names the deployer and re-enrolls no slot" do
    Given "GitHub selects dev and a retired repo; the plan selects dev and plans"
    github = github_agent_group(repos: ["d3mlabs/dev", "d3mlabs/retired"])
    slots = [enrolled_agent_slot(1, registration: agent_registration(fleet: FLEET, generation: GENERATION))]

    When
    result = diff(fleet_plan(families: [agent_family(1)]), slots, groups: { id("d3mlabs:ai-flow") => github })

    Then
    result.groups.length == 1
    state = result.groups.first
    !state.as_declared?
    state.drift == ["selection lacks d3mlabs/plans", "selection has d3mlabs/retired"]
    state.to_s == "group d3mlabs:ai-flow: selection lacks d3mlabs/plans; selection has d3mlabs/retired — the deployer's: " \
      "`dev deploy runners` at d3mlabs/fleet"
    result.amends == [] && result.unchanged == [id("d3mlabs:ai-flow:agent")]
    result.empty?
  end

  test "a group whose pins moved is drift the host observes; the families in it stand, since the pin is the group's" do
    Given
    github = github_agent_group(workflows: ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/heads/main"])
    slots = [enrolled_agent_slot(1, registration: agent_registration(fleet: FLEET, generation: GENERATION))]

    When
    result = diff(fleet_plan(families: [agent_family(1)]), slots, groups: { id("d3mlabs:ai-flow") => github })

    Then
    result.groups.first.drift == ["pinned to d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/heads/main, not #{AGENT_PIN}"]
    result.amends == []
    result.unchanged == [id("d3mlabs:ai-flow:agent")]
  end

  test "a group the org lacks, or holds at another visibility, is drift naming the deployer; one as declared says so" do
    When
    absent = diff(fleet_plan(families: [agent_family(1)]), [], groups: { id("d3mlabs:ai-flow") => nil })
    visibility = diff(fleet_plan(families: [agent_family(1)]), [],
      groups: { id("d3mlabs:ai-flow") => github_agent_group(visibility: "all", workflows: [], repos: []) })
    declared = diff(fleet_plan(families: [agent_family(1)]), [])

    Then
    absent.groups.first.drift == ["absent at d3mlabs"]
    visibility.groups.first.drift == ["visibility all, not selected", "pinned to nothing, not #{AGENT_PIN}", "selection lacks d3mlabs/dev, d3mlabs/plans"]
    declared.groups.first.as_declared?
    declared.groups.first.to_s == "group d3mlabs:ai-flow as declared"
  end

  test "a group no family of this host sits in is not this host's to converge, whatever GitHub holds" do
    Given "the plan puts only the lane here; the group's record is stale"
    plan = fleet_plan(families: [lane_family], groups: [agent_group])

    When
    result = diff(plan, [enrolled_lane_slot(registration: lane_registration(fleet: FLEET, generation: GENERATION))], groups: { id("d3mlabs:ai-flow") => nil })

    Then
    result.groups == []
    result.empty?
  end

  test "transitions are listed by id, whatever order the plan or the host listed them in" do
    Given "two families to enroll, one to retire, listed out of order"
    plan = fleet_plan(families: [agent_family(1), lane_family], groups: [])

    When
    result = diff(plan, [enrolled_agent_slot(1)], groups: {})

    Then
    result.enrolls.map(&:id) == [id("d3mlabs/cellbound-3d:build-host")]
    result.amends.map(&:id) == [id("d3mlabs:ai-flow:agent")]
    result.ids == [id("d3mlabs/cellbound-3d:build-host"), id("d3mlabs:ai-flow:agent")]
  end

  test "equal diffs are equal" do
    Given
    slots = [enrolled_agent_slot(1)]

    Expect
    diff(fleet_plan, slots) == diff(fleet_plan, slots)
    diff(fleet_plan, slots) != diff(fleet_plan(version: "2.5.0"), slots)
    diff(fleet_plan, slots) != diff(fleet_plan, slots + [enrolled_snappy_slot])
  end

  test "an enroll, a retire, another owner's family and a group state are values: equal by what they name" do
    Given
    slot = ->(n) { DIFF::Slot.new(id: id("d3mlabs:ai-flow:agent:#{n}"), name: "box-agent-#{n}", dir: "/home/runner/actions-runner-agent-#{n}", enrolled: true) }

    Expect
    assert_value_semantics(DIFF::Enroll.new(family: agent_family(2)), equal_to: DIFF::Enroll.new(family: agent_family(2)), unequal_to: [DIFF::Enroll.new(family: agent_family(3))])
    assert_value_semantics(DIFF::Retire.new(id: id("d3mlabs:ai-flow:agent"), slots: [slot.call(1)]),
      equal_to: DIFF::Retire.new(id: id("d3mlabs:ai-flow:agent"), slots: [slot.call(1)]),
      unequal_to: [DIFF::Retire.new(id: id("d3mlabs:ai-flow:agent"), slots: [slot.call(2)])])
    assert_value_semantics(DIFF::AnotherOwners.new(id: id("JPDuchesne/snappy:build-host")),
      equal_to: DIFF::AnotherOwners.new(id: id("JPDuchesne/snappy:build-host")),
      unequal_to: [DIFF::AnotherOwners.new(id: id("JPDuchesne/snappy:agent"))])
    assert_value_semantics(DIFF::GroupState.new(group: agent_group, fleet: FLEET, drift: ["absent at d3mlabs"]),
      equal_to: DIFF::GroupState.new(group: agent_group, fleet: FLEET, drift: ["absent at d3mlabs"]),
      unequal_to: [DIFF::GroupState.new(group: agent_group, fleet: FLEET, drift: [])])
  end
end
