# typed: false
# frozen_string_literal: true

require "test_helper"
require "etc"
require "pathname"
require "stringio"
require "tmpdir"
require "support/fleet_fixtures"
require "dev/cli/fleet_host_reader"
require "dev/fleet/host_record"
require "dev/fleet/plan_archive"
require "dev/runner_discovery"
require "dev/runner_registry"
require "dev/runner_user"
require "dev/ui"

# GitHub for the reader: every runner online with the agent labels, the
# ai-flow group as given, and a record of which groups were asked for.
class ReaderRegistryFake
  attr_reader :group_asks

  # @param labels [Hash{String => Array<String>}] a runner's labels when not the agent's, by name
  def initialize(group: nil, repos: [], labels: {})
    @group = group
    @repos = repos
    @labels = labels
    @group_asks = []
  end

  def find(scope:, name:)
    Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: @labels.fetch(name, ["ai-ask", "ai-edit"]), status: "online", name: name)
  end

  def group(org:, name:)
    @group_asks << [org, name]
    @group
  end

  def group_repositories(org:, group_id:)
    @repos.each_with_index.map { |full_name, i| Dev::RunnerRegistry::GroupRepository.new(id: i + 1, full_name: full_name) }
  end
end unless defined?(ReaderRegistryFake)

transform!(RSpock::AST::Transformation)
class Dev::Cli::FleetHostReaderTest < Minitest::Test
  include FleetFixtures

  READER = Dev::Cli::FleetHostReader

  def setup
    @root = Pathname.new(Dir.mktmpdir)
    @home = (@root / "home").to_s
    @runner_home = (@root / "runner-home").to_s
    FileUtils.mkdir_p([@home, @runner_home])
    @ui = Dev::NoUi.new(out: StringIO.new)
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  # @return [Pathname] a stage holding the plan
  def stage(plan)
    dir = @root / "stage"
    dir.mkpath
    (dir / "plan.yml").write(plan.render)
    dir
  end

  # @param runner_user [Dev::RunnerUser, nil] the host rule's user, whose home is scanned too
  # @param records [Dev::Fleet::HostRecord::Store] the host's fleet records: none by default, never this machine's
  def reader(registry: ReaderRegistryFake.new, runner_user: nil, hostname: HOST, records: host_records, operator: "jpd")
    READER.new(
      discovery: Dev::RunnerDiscovery.new(home: @home), registry: registry,
      runner_user_factory: ->(_ui) { runner_user }, hostname: -> { hostname },
      host_records: records, operator: operator,
    )
  end

  def host_records
    Dev::Fleet::HostRecord::Store.new(dir: (@root / "fleets").to_s)
  end

  # dev#1208: the fleet names the host — the record `join` wrote — and the
  # hostname stands in only on a host that never joined the plan's fleet.
  test "a host recorded under a fleet's name is found in the plan under it, whatever its hostname; its management slot is read with the operator" do
    Given "a host `join`ed to d3mlabs/fleet as jpd-mbp, hostname Mac, its management slot enrolled"
    records = host_records
    records.write!(Dev::Fleet::HostRecord.new(fleet: FLEET, name: Dev::Fleet::HostName.new("jpd-mbp"), registration_id: 41, joined_at: Time.utc(2026, 12, 28)))
    write_enrollment(@home, MANAGEMENT_DIR, scope: FLEET, name: "jpd-mbp-fleet", registration: management_registration, agent_id: 41)
    registry = ReaderRegistryFake.new(labels: { "jpd-mbp-fleet" => ["fleet", "host-jpd-mbp"] })
    plan = fleet_plan(families: [agent_family(1)], groups: [], host: "jpd-mbp")

    When
    reading = reader(registry: registry, hostname: "Mac", records: records, operator: Etc.getpwuid(Process.uid).name).read(stage(plan), ui: @ui)

    Then
    reading.diff.host == "jpd-mbp"
    reading.diff.host_declared?
    reading.diff.management.state == Dev::Fleet::Diff::ManagementSlot::State::Enrolled
    reading.diff.enrolls.map(&:id) == [id("d3mlabs:ai-flow:agent")]
  end

  test "a record of another fleet does not name the host for this plan: the hostname does, and the host is in no fleet's plan under it" do
    Given
    records = host_records
    records.write!(Dev::Fleet::HostRecord.new(fleet: "acme/fleet", name: Dev::Fleet::HostName.new("box"), registration_id: 9, joined_at: Time.utc(2026, 12, 28)))

    When
    reading = reader(hostname: "Mac", records: records).read(stage(fleet_plan), ui: @ui)

    Then
    reading.diff.host == "Mac"
    !reading.diff.host_declared?
  end

  test "the management slot's service running as another user than the operator reads as behind" do
    Given
    records = host_records
    records.write!(Dev::Fleet::HostRecord.new(fleet: FLEET, name: Dev::Fleet::HostName.new("box"), registration_id: 41, joined_at: Time.utc(2026, 12, 28)))
    write_enrollment(@home, MANAGEMENT_DIR, scope: FLEET, name: MANAGEMENT_NAME, registration: management_registration, agent_id: 41)
    registry = ReaderRegistryFake.new(labels: { MANAGEMENT_NAME => MANAGEMENT_LABELS })

    When
    reading = reader(registry: registry, records: records, operator: "someone-else").read(stage(fleet_plan(families: [], groups: [])), ui: @ui)

    Then
    reading.diff.management.state == Dev::Fleet::Diff::ManagementSlot::State::Behind
    reading.diff.management.behind == ["user #{Etc.getpwuid(Process.uid).name}, not someone-else"]
  end

  test "the reader's defaults are this host's: the user by the host rule, the name by the hostname — the seams a test injects" do
    Given
    defaults = READER.new

    When
    defaults.read(stage(fleet_plan), ui: @ui)

    Then "the host rule's probe is the first thing asked"
    probed = raises(Dev::HostProbeGuard::ProbedError)
    probed.message.include?("host_os:")
  end

  test "the plan is read, the host's enrollments under both homes are read, the host is named by its hostname, and the diff is theirs" do
    Given "one slot under the operator's home, one under the runner user's; the plan declares three"
    write_enrollment(@home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow", registration: agent_registration)
    write_enrollment(@runner_home, "actions-runner-agent-2", scope: "d3mlabs", name: "box-agent-2", pool: "ai-flow", registration: agent_registration)
    runner_user = Dev::RunnerUser.new(name: "runner", home_of: ->(_user) { @runner_home }, brew: nil, path: "/usr/bin", tap: nil, operator: "human", ui: @ui)
    group = Dev::RunnerRegistry::Group.new(id: 7, name: "ai-flow", visibility: "selected", allows_public_repositories: false,
      restricted_to_workflows: true, selected_workflows: [AGENT_PIN])
    registry = ReaderRegistryFake.new(group: group, repos: ["d3mlabs/dev", "d3mlabs/plans"])
    plan = fleet_plan(families: [agent_family(3)])

    When
    reading = reader(registry: registry, runner_user: runner_user).read(stage(plan), ui: @ui)

    Then
    reading.plan == plan
    reading.runner_user == runner_user
    reading.diff.host == "box"
    reading.diff.host_declared?
    reading.diff.amends.first.kept.map(&:dir) == ["#{@home}/actions-runner-agent", "#{@runner_home}/actions-runner-agent-2"]
    reading.diff.amends.first.added.map(&:name) == ["box-agent-3"]
    reading.diff.groups.map(&:as_declared?) == [true]
    reading.enrolled.read.families.first.slots.length == 2
    registry.group_asks == [["d3mlabs", "ai-flow"]]
  end

  test "only the groups this host's families sit in are asked of GitHub; a host the plan does not declare asks for none" do
    Given "a plan with two groups, the host in one"
    other = PLAN::Group.new(id: id("d3mlabs:ue-hosted"), contract: Dev::RunnerGroupContract.new(name: "ue-hosted", visibility: "all"), repos: [])
    plan = fleet_plan(families: [agent_family(1)], groups: [agent_group, other])
    registry = ReaderRegistryFake.new
    elsewhere = ReaderRegistryFake.new

    When
    declared = reader(registry: registry).read(stage(plan), ui: @ui)
    undeclared = reader(registry: elsewhere, hostname: "elsewhere").read(stage(plan), ui: @ui)

    Then
    registry.group_asks == [["d3mlabs", "ai-flow"]]
    declared.diff.groups.first.drift == ["absent at d3mlabs"]
    elsewhere.group_asks == []
    !undeclared.diff.host_declared?
  end

  test "a plan of a schema this dev does not read is refused before the host is read" do
    Given
    dir = @root / "newer"
    dir.mkpath
    (dir / "plan.yml").write("schema: 3\ngeneration: {}\n")

    When
    reader.read(dir, ui: @ui)

    Then
    raises(Dev::Fleet::Plan::UnknownSchemaError)
  end
end
