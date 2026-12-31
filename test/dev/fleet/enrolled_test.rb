# typed: false
# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "support/fleet_fixtures"
require "dev/fleet/enrolled"
require "dev/runner_discovery"
require "dev/runner_registry"

# GitHub's side for the reader: runners by name with their labels (nil:
# lost), one group by name with its selection.
class EnrolledRegistryFake
  attr_reader :asks

  def initialize(runners: {}, group: nil, repos: [], error: nil)
    @runners = runners
    @group = group
    @repos = repos
    @error = error
    @asks = []
  end

  def find(scope:, name:)
    @asks << [:find, scope, name]
    raise @error if @error

    labels = @runners[name]
    labels && Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: labels, status: "online")
  end

  def group(org:, name:)
    @asks << [:group, org, name]
    @group
  end

  def group_repositories(org:, group_id:)
    @asks << [:group_repositories, org, group_id]
    @repos.each_with_index.map { |full_name, i| Dev::RunnerRegistry::GroupRepository.new(id: i + 1, full_name: full_name) }
  end
end unless defined?(EnrolledRegistryFake)

transform!(RSpock::AST::Transformation)
class Dev::Fleet::EnrolledTest < Minitest::Test
  include FleetFixtures

  ENROLLED = Dev::Fleet::Enrolled

  def setup
    @home = Dir.mktmpdir
  end

  def teardown
    FileUtils.rm_rf(@home)
  end

  def reader(registry)
    ENROLLED::Reader.new(discovery: Dev::RunnerDiscovery.new(home: @home), registry: registry)
  end

  test "the host's enrollments read as families by id, slots in ordinal order whatever discovery's order, each with its record and GitHub's labels" do
    Given "two agent slots and a lane, the lane's record from before the fleet"
    stamped = agent_registration(fleet: FLEET, generation: GENERATION)
    write_enrollment(@home, "actions-runner-agent-2", scope: "d3mlabs", name: "box-agent-2", pool: "ai-flow", registration: stamped)
    write_enrollment(@home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow", registration: stamped)
    write_enrollment(@home, "actions-runner-cellbound-3d", scope: "d3mlabs/cellbound-3d", name: "box", registration: lane_registration)
    registry = EnrolledRegistryFake.new(runners: { "box-agent" => AGENT_LABELS, "box-agent-2" => AGENT_LABELS, "box" => ["cellbound-3d"] })

    When
    enrolled = reader(registry).read

    Then
    enrolled.families.map(&:id) == [id("d3mlabs/cellbound-3d:build-host"), id("d3mlabs:ai-flow:agent")]
    agent = enrolled.family(id("d3mlabs:ai-flow:agent"))
    agent.slots.map(&:number) == [1, 2]
    agent.slots.map(&:name) == ["box-agent", "box-agent-2"]
    agent.slots.map(&:dir) == ["#{@home}/actions-runner-agent", "#{@home}/actions-runner-agent-2"]
    agent.scope == "d3mlabs"
    agent.registration == stamped
    agent.labels == AGENT_LABELS
    agent.confined?
    agent.address == Dev::RunnerRole::Address.parse("ai-flow:agent")
    agent.version == "1.3.0"
    agent.fleet == FLEET && agent.generation == GENERATION
    enrolled.fleet == FLEET

    lane = enrolled.family(id("d3mlabs/cellbound-3d:build-host"))
    lane.slots.map(&:number) == [1]
    lane.scope == "d3mlabs/cellbound-3d"
    !lane.confined?
    lane.address.nil? && lane.version.nil? && lane.fleet.nil?
  end

  test "a slot GitHub has lost reads with no labels; a slot without a record reads with none; a host with no stamped record names no fleet" do
    Given
    write_enrollment(@home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    registry = EnrolledRegistryFake.new(runners: {})

    When
    enrolled = reader(registry).read

    Then "without a record the role is known by its pool alone (RunnerDiscovery#ids), so the family is named for the group"
    enrolled.families.map(&:id) == [id("d3mlabs:ai-flow:ai-flow")]
    family = enrolled.family(id("d3mlabs:ai-flow:ai-flow"))
    family.labels.nil?
    family.registration.nil?
    !family.confined?
    enrolled.fleet.nil?
    enrolled.family(id("d3mlabs:ai-flow:orchestrator")).nil?
  end

  test "a host with nothing enrolled reads as no families" do
    Expect
    reader(EnrolledRegistryFake.new).read == ENROLLED.new(families: [])
    reader(EnrolledRegistryFake.new).read.families == []
  end

  test "GitHub unreachable surfaces as the registry's error" do
    Given
    write_enrollment(@home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")

    When
    reader(EnrolledRegistryFake.new(error: Dev::RunnerRegistry::QueryError.new("gh: offline"))).read

    Then
    raises(Dev::RunnerRegistry::QueryError)
  end

  test "a group reads with its visibility, pins and selection; an org without it reads nil; an open group's selection is not asked" do
    Given
    selected = Dev::RunnerRegistry::Group.new(id: 7, name: "ai-flow", visibility: "selected", allows_public_repositories: false,
      restricted_to_workflows: true, selected_workflows: [AGENT_PIN])
    open = Dev::RunnerRegistry::Group.new(id: 8, name: "ai-flow", visibility: "all", allows_public_repositories: false,
      restricted_to_workflows: false, selected_workflows: [])
    with_selection = EnrolledRegistryFake.new(group: selected, repos: ["d3mlabs/dev"])
    open_registry = EnrolledRegistryFake.new(group: open)

    When
    read = reader(with_selection).group(id("d3mlabs:ai-flow"))
    opened = reader(open_registry).group(id("d3mlabs:ai-flow"))
    absent = reader(EnrolledRegistryFake.new).group(id("d3mlabs:ai-flow"))

    Then
    read == ENROLLED::Group.new(id: id("d3mlabs:ai-flow"), visibility: "selected", workflows: [AGENT_PIN], repos: ["d3mlabs/dev"])
    with_selection.asks == [[:group, "d3mlabs", "ai-flow"], [:group_repositories, "d3mlabs", 7]]
    opened == ENROLLED::Group.new(id: id("d3mlabs:ai-flow"), visibility: "all", workflows: [], repos: [])
    open_registry.asks == [[:group, "d3mlabs", "ai-flow"]]
    absent.nil?
  end

  test "the group reader the host's frame and the fleet's deployer share answers as the host reader does, on its own" do
    Given
    selected = Dev::RunnerRegistry::Group.new(id: 7, name: "ai-flow", visibility: "selected", allows_public_repositories: false,
      restricted_to_workflows: true, selected_workflows: [AGENT_PIN])
    registry = EnrolledRegistryFake.new(group: selected, repos: ["d3mlabs/dev"])

    When
    read = ENROLLED::GroupReader.new(registry:).read(id("d3mlabs:ai-flow"))

    Then
    read == ENROLLED::Group.new(id: id("d3mlabs:ai-flow"), visibility: "selected", workflows: [AGENT_PIN], repos: ["d3mlabs/dev"])
    registry.asks == [[:group, "d3mlabs", "ai-flow"], [:group_repositories, "d3mlabs", 7]]
  end

  test "equal readings are equal" do
    Expect
    ENROLLED.of([enrolled_agent_slot(1)]) == ENROLLED.of([enrolled_agent_slot(1)])
    ENROLLED.of([enrolled_agent_slot(1)]) != ENROLLED.of([enrolled_agent_slot(2)])
    ENROLLED.of([enrolled_agent_slot(2), enrolled_agent_slot(1)]).families.first.slots.map(&:number) == [1, 2]
  end
end
