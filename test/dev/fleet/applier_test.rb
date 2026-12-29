# typed: false
# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "support/fleet_fixtures"
require "support/recording_ui"
require "dev/fleet/applier"
require "dev/fleet/diff"
require "dev/fleet/enrolled"
require "dev/fleet/host_verbs"
require "dev/fleet/slot_service"
require "dev/runner_discovery"
require "dev/slot_registration"

# plans#95's verbs as `apply` drives them, recording every call in order
# as `[verb, *what]`. `register_slot` and `register_family` write the
# record register writes when given a home to write under, so the stamp
# at the end finds it; a verb named in `failing` raises.
class RecordingHostVerbs < Dev::Fleet::HostVerbs
  attr_reader :calls

  def initialize(home: nil, failing: nil)
    super()
    @home = home
    @failing = failing
    @calls = []
  end

  def register_family(plan:, family:)
    @calls << [:register_family, family.id.to_s, family.slots]
    raise "register refused" if @failing == :register_family
  end

  def register_slot(plan:, family:, slot:)
    @calls << [:register_slot, slot.id.to_s, slot.dir, slot.name]
    raise "register refused" if @failing == :register_slot

    write_record(slot) if @home
  end

  def unregister(slot:)
    @calls << [:unregister, slot.id.to_s]
  end

  def grant(repo:, group:, revoke:)
    @calls << [revoke ? :revoke : :grant, repo, group.to_s]
  end

  private

  # The record register writes for a slot read from the plan: no fleet
  # yet — the stamp is the applier's.
  def write_record(slot)
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/ai-flow", org: true, role: "ai-flow:agent", repo_given: false, confined_as: "ai-agent",
      dev_version: Dev::Version.current, role_address: Dev::RunnerRole::Address.parse("ai-flow:agent"), role_ref: "1.3.0", role_version: "1.3.0",
    )
    FileUtils.mkdir_p(slot.dir)
    File.write(File.join(slot.dir, Dev::SlotRegistration::FILE), registration.to_json)
  end
end unless defined?(RecordingHostVerbs)

# The slots' services, recorded: `[:stop, dir]`, `[:start, dir]`.
class RecordingSlotService < Dev::Fleet::SlotService
  attr_reader :calls

  def initialize
    super(executor: nil, host_platform: "linux")
    @calls = []
  end

  def stop(dir)
    @calls << [:stop, dir]
  end

  def start(dir)
    @calls << [:start, dir]
  end
end unless defined?(RecordingSlotService)

# GitHub's busy flag per runner name: a queue of answers per name, the
# last one repeating — `"box-agent" => [true, true, false]` is a slot
# busy for two polls. Records every ask. `find` answers the labels
# Enrolled::Reader reads.
class BusyRegistry
  attr_reader :asks

  def initialize(busy: {}, labels: ["ai-ask", "ai-edit"])
    @busy = busy.transform_values(&:dup)
    @labels = labels
    @asks = []
  end

  def busy?(scope:, name:)
    @asks << name
    answers = @busy.fetch(name, [false])
    answers.length > 1 ? answers.shift : answers.first
  end

  def find(scope:, name:)
    Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: @labels, status: "online")
  end
end unless defined?(BusyRegistry)

transform!(RSpock::AST::Transformation)
class Dev::Fleet::ApplierTest < Minitest::Test
  include FleetFixtures

  APPLIER = Dev::Fleet::Applier

  def setup
    @home = Dir.mktmpdir
    @ui = RecordingUi.new
    @verbs = RecordingHostVerbs.new(home: @home)
    @service = RecordingSlotService.new
    @slept = []
  end

  def teardown
    FileUtils.rm_rf(@home)
  end

  # @param registry [BusyRegistry]
  # @param wait [Integer]
  # @return [Dev::Fleet::Applier] over the host under @home
  def applier(registry: BusyRegistry.new, wait: 60, verbs: @verbs)
    APPLIER.new(
      verbs: verbs, service: @service, registry: registry, enrolled: enrolled_reader(registry),
      writer: Dev::SlotRegistration::Writer.new, wait: wait, sleeper: ->(seconds) { @slept << seconds },
    )
  end

  def enrolled_reader(registry)
    Dev::Fleet::Enrolled::Reader.new(discovery: Dev::RunnerDiscovery.new(home: @home), registry: registry)
  end

  # Agent slot `number` enrolled under @home with the record.
  def enroll_agent(number, registration: agent_registration)
    suffix = number == 1 ? "" : "-#{number}"
    write_enrollment(@home, "actions-runner-agent#{suffix}", scope: "d3mlabs", name: "box-agent#{suffix}", pool: "ai-flow", registration: registration)
  end

  def enroll_lane(registration: lane_registration)
    write_enrollment(@home, "actions-runner-cellbound-3d", scope: "d3mlabs/cellbound-3d", name: "box", registration: registration)
  end

  # The diff of the plan against the host under @home, as the reader reads it.
  def diff_of(plan, registry: BusyRegistry.new, groups: { id("d3mlabs:ai-flow") => github_agent_group })
    Dev::Fleet::Diff.between(plan: plan, host: HOST, enrolled: enrolled_reader(registry).read, groups: groups)
  end

  def record_in(dir)
    Dev::SlotRegistration.read(dir)
  end

  def notes
    @ui.rows.select { |kind, _text, _depth| kind == :note }.map { |_kind, text, _depth| text }
  end

  test "a host the plan does not declare is refused before anything runs, naming the hosts the plan has" do
    Given
    enroll_agent(1)
    plan = fleet_plan(host: "other")
    diff = diff_of(plan)

    When
    applier.apply!(plan: plan, diff: diff, ui: @ui)

    Then
    error = raises(APPLIER::UndeclaredHostError)
    error.message == "box is not in d3mlabs/fleet@2.4.0's plan — the fleet declares hosts: other; add the host to the pools file's `hosts:` block, " \
      "or run this on a host it declares"
    @verbs.calls == []
    @service.calls == []
  end

  test "an enroll is one register of the family whole, no drain and no service stop (nothing runs there yet)" do
    Given
    plan = fleet_plan(families: [agent_family(3)])
    registry = BusyRegistry.new
    diff = diff_of(plan, registry: registry)

    When
    applier(registry: registry).apply!(plan: plan, diff: diff, ui: @ui)

    Then
    @verbs.calls == [[:register_family, "d3mlabs:ai-flow:agent", 3]]
    @service.calls == []
    registry.asks == []
    @ui.rows.include?([:frame, "enroll d3mlabs:ai-flow:agent", 0])
    notes.include?("{{v}} 3 slots enrolled")
  end

  test "another owner's family on the host is touched by nothing: not drained, not unregistered, its record not stamped" do
    Given "the agent as declared, and JPDuchesne/snappy's build host enrolled by hand beside it"
    enroll_agent(1, registration: agent_registration(fleet: FLEET, generation: GENERATION))
    snappy = write_enrollment(@home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "box", registration: snappy_registration)
    plan = fleet_plan(families: [agent_family(1)], groups: [])
    registry = BusyRegistry.new
    diff = diff_of(plan, registry: registry, groups: {})

    When
    applier(registry: registry).apply!(plan: plan, diff: diff, ui: @ui)

    Then
    @verbs.calls == []
    @service.calls == []
    registry.asks == []
    record_in(snappy).fleet.nil?
    notes.none? { |text| text.include?("held by") }
  end

  test "a retire drains and unregisters every slot by id, in ordinal order" do
    Given "two agent slots the plan (holding only the lane) does not declare"
    enroll_agent(1)
    enroll_agent(2)
    plan = fleet_plan(families: [lane_family], groups: [])
    diff = diff_of(plan, groups: {})

    When
    applier.apply!(plan: plan, diff: diff, ui: @ui)

    Then
    @verbs.calls == [
      [:unregister, "d3mlabs:ai-flow:agent:1"],
      [:unregister, "d3mlabs:ai-flow:agent:2"],
      [:register_family, "d3mlabs/cellbound-3d:build-host", 1],
    ]
    @ui.rows.include?([:frame, "retire d3mlabs:ai-flow:agent", 0])
  end

  test "an amend that re-enrolls: each kept slot is drained, its service stopped, register run in its own dir under its own name — _work kept" do
    Given "two slots at 1.2.0; the plan at 1.3.0"
    enroll_agent(1, registration: agent_registration(version: "1.2.0"))
    enroll_agent(2, registration: agent_registration(version: "1.2.0"))
    plan = fleet_plan(families: [agent_family(2)])
    diff = diff_of(plan)

    When
    applier.apply!(plan: plan, diff: diff, ui: @ui)

    Then
    diff.amends.first.re_enrolls?
    @verbs.calls == [
      [:register_slot, "d3mlabs:ai-flow:agent:1", "#{@home}/actions-runner-agent", "box-agent"],
      [:register_slot, "d3mlabs:ai-flow:agent:2", "#{@home}/actions-runner-agent-2", "box-agent-2"],
    ]
    @service.calls == [[:stop, "#{@home}/actions-runner-agent"], [:stop, "#{@home}/actions-runner-agent-2"]]
    notes.include?("{{v}} slot 1 (box-agent) re-enrolled in place, _work kept")
  end

  test "a register that fails on a kept slot has the slot's service started again, and the failure surfaces" do
    Given
    enroll_agent(1, registration: agent_registration(version: "1.2.0"))
    plan = fleet_plan(families: [agent_family(1)])
    diff = diff_of(plan)
    failing = RecordingHostVerbs.new(failing: :register_slot)

    When
    applier(verbs: failing).apply!(plan: plan, diff: diff, ui: @ui)

    Then
    error = raises(RuntimeError)
    error.message == "register refused"
    @service.calls == [[:stop, "#{@home}/actions-runner-agent"], [:start, "#{@home}/actions-runner-agent"]]
  end

  test "a plan shrinking a family drains and unregisters the dropped slots; the kept ones are untouched" do
    Given "three slots stamped at this generation; the plan says two"
    held = agent_registration(fleet: FLEET, generation: GENERATION)
    enroll_agent(1, registration: held)
    enroll_agent(2, registration: held)
    enroll_agent(3, registration: held)
    shrink = fleet_plan(families: [agent_family(2)])
    shrink_diff = diff_of(shrink)

    When
    applier.apply!(plan: shrink, diff: shrink_diff, ui: @ui)

    Then
    @verbs.calls == [[:unregister, "d3mlabs:ai-flow:agent:3"]]
    @service.calls == []
    notes.include?("{{v}} 2 slots kept as enrolled; nothing moved")
  end

  test "a plan growing a family enrolls the added slots in their own dirs beside the kept ones, which are untouched" do
    Given "two slots stamped at this generation; the plan says four"
    held = agent_registration(fleet: FLEET, generation: GENERATION)
    enroll_agent(1, registration: held)
    enroll_agent(2, registration: held)
    grow = fleet_plan(families: [agent_family(4)])

    When
    applier.apply!(plan: grow, diff: diff_of(grow), ui: @ui)

    Then
    @verbs.calls == [
      [:register_slot, "d3mlabs:ai-flow:agent:3", "#{@home}/actions-runner-agent-3", "box-agent-3"],
      [:register_slot, "d3mlabs:ai-flow:agent:4", "#{@home}/actions-runner-agent-4", "box-agent-4"],
    ]
    @service.calls == []
    notes.include?("{{v}} slot 4 (box-agent-4) enrolled in #{@home}/actions-runner-agent-4")
  end

  test "a group's selection converges through grant and revoke, after the families" do
    Given
    enroll_agent(1, registration: agent_registration(fleet: FLEET, generation: GENERATION))
    plan = fleet_plan(families: [agent_family(1)])
    diff = diff_of(plan, groups: { id("d3mlabs:ai-flow") => github_agent_group(repos: ["d3mlabs/dev", "d3mlabs/retired"]) })

    When
    applier.apply!(plan: plan, diff: diff, ui: @ui)

    Then
    @verbs.calls == [[:grant, "d3mlabs/plans", "d3mlabs:ai-flow"], [:revoke, "d3mlabs/retired", "d3mlabs:ai-flow"]]
    @ui.rows.include?([:frame, "group d3mlabs:ai-flow", 0])
  end

  test "a group whose pins alone moved is re-converged by the families' register; grant has nothing to do" do
    Given
    enroll_agent(1, registration: agent_registration(fleet: FLEET, generation: GENERATION))
    plan = fleet_plan(families: [agent_family(1)])
    diff = diff_of(plan, groups: { id("d3mlabs:ai-flow") => github_agent_group(workflows: ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/heads/main"]) })

    When
    applier.apply!(plan: plan, diff: diff, ui: @ui)

    Then
    @verbs.calls == [[:register_slot, "d3mlabs:ai-flow:agent:1", "#{@home}/actions-runner-agent", "box-agent"]]
    @ui.rows.none? { |kind, text, _depth| kind == :frame && text.start_with?("group ") }
  end

  test "a plan the host already matches is a no-op apart from the records gaining the generation" do
    Given "two slots registered by hand, matching the plan"
    enroll_agent(1)
    enroll_agent(2)
    plan = fleet_plan(families: [agent_family(2)])
    diff = diff_of(plan)

    When
    applier.apply!(plan: plan, diff: diff, ui: @ui)

    Then
    @verbs.calls == []
    @service.calls == []
    record_in("#{@home}/actions-runner-agent").fleet_generation == "d3mlabs/fleet@2.4.0"
    record_in("#{@home}/actions-runner-agent-2").fleet_generation == "d3mlabs/fleet@2.4.0"
    record_in("#{@home}/actions-runner-agent").role_version == "1.3.0"
    notes.last == "{{v}} 2 records now held by d3mlabs/fleet@2.4.0"
  end

  test "a re-enrolled slot's fresh record is stamped too, and a second apply of the same plan finds nothing to do" do
    Given "the plan applied once over a slot at 1.2.0"
    enroll_agent(1, registration: agent_registration(version: "1.2.0"))
    plan = fleet_plan(families: [agent_family(1)])
    applier.apply!(plan: plan, diff: diff_of(plan), ui: @ui)
    @verbs.calls.clear

    When "applied again"
    again = diff_of(plan)
    applier.apply!(plan: plan, diff: again, ui: @ui)

    Then "the record was stamped by the first apply; the second is empty and writes no note"
    record_in("#{@home}/actions-runner-agent").fleet_generation == "d3mlabs/fleet@2.4.0"
    again.empty?
    @verbs.calls == []
    notes.count { |text| text.include?("now held by d3mlabs/fleet@2.4.0") } == 1
  end

  test "a slot busy at first is waited for: asked every poll until idle, then acted on" do
    Given "slot 1 busy for two polls"
    enroll_agent(1, registration: agent_registration(version: "1.2.0"))
    registry = BusyRegistry.new(busy: { "box-agent" => [true, true, true, false] })
    plan = fleet_plan(families: [agent_family(1)])
    diff = diff_of(plan, registry: registry)
    registry.asks.clear

    When
    applier(registry: registry, wait: 60).apply!(plan: plan, diff: diff, ui: @ui)

    Then
    registry.asks == ["box-agent", "box-agent", "box-agent", "box-agent"]
    @slept == [15, 15, 15]
    @verbs.calls == [[:register_slot, "d3mlabs:ai-flow:agent:1", "#{@home}/actions-runner-agent", "box-agent"]]
    @ui.rows.include?([:spin, "slot 1 (box-agent) is running a job — waiting up to 60s for it to finish", 1])
  end

  test "a slot still busy when the wait runs out is left as it is and named; the rest is applied; the apply exits non-zero; its record is not stamped" do
    Given "slot 1 busy throughout, slot 2 idle; the plan moves the role under both"
    enroll_agent(1, registration: agent_registration(version: "1.2.0"))
    enroll_agent(2, registration: agent_registration(version: "1.2.0"))
    registry = BusyRegistry.new(busy: { "box-agent" => [true] })
    plan = fleet_plan(families: [agent_family(2)])
    diff = diff_of(plan, registry: registry)

    When
    applier(registry: registry, wait: 30).apply!(plan: plan, diff: diff, ui: @ui)

    Then
    error = raises(APPLIER::SlotsBusyError)
    error.message == "1 slot still busy after 30s, left as it was: d3mlabs:ai-flow:agent:1 — the rest of the plan is applied; " \
      "re-run `dev runner apply` when the job finishes"
    @verbs.calls == [[:register_slot, "d3mlabs:ai-flow:agent:2", "#{@home}/actions-runner-agent-2", "box-agent-2"]]
    @service.calls == [[:stop, "#{@home}/actions-runner-agent-2"]]
    @slept == [15, 15]
    notes.include?("{{x}} slot 1 (box-agent) still busy after 30s — left as it is")
    record_in("#{@home}/actions-runner-agent").fleet.nil?
    record_in("#{@home}/actions-runner-agent-2").fleet_generation == "d3mlabs/fleet@2.4.0"
  end

  test "two slots still busy are named together, in the plural" do
    Given "both slots busy throughout; the plan moves the role under both"
    enroll_agent(1, registration: agent_registration(version: "1.2.0"))
    enroll_agent(2, registration: agent_registration(version: "1.2.0"))
    registry = BusyRegistry.new(busy: { "box-agent" => [true], "box-agent-2" => [true] })
    plan = fleet_plan(families: [agent_family(2)])
    diff = diff_of(plan, registry: registry)

    When
    applier(registry: registry, wait: 30).apply!(plan: plan, diff: diff, ui: @ui)

    Then
    error = raises(APPLIER::SlotsBusyError)
    error.message == "2 slots still busy after 30s, left as they were: d3mlabs:ai-flow:agent:1, d3mlabs:ai-flow:agent:2 — " \
      "the rest of the plan is applied; re-run `dev runner apply` when the jobs finish"
    @verbs.calls == []
    record_in("#{@home}/actions-runner-agent").fleet.nil?
    record_in("#{@home}/actions-runner-agent-2").fleet.nil?
  end

  test "a slot to retire that stays busy is left enrolled" do
    Given
    enroll_agent(1)
    registry = BusyRegistry.new(busy: { "box-agent" => [true] })
    plan = fleet_plan(families: [lane_family], groups: [])
    diff = diff_of(plan, registry: registry, groups: {})

    When
    applier(registry: registry, wait: 15).apply!(plan: plan, diff: diff, ui: @ui)

    Then
    error = raises(APPLIER::SlotsBusyError)
    error.message.start_with?("1 slot still busy after 15s")
    @verbs.calls == [[:register_family, "d3mlabs/cellbound-3d:build-host", 1]]
  end

  test "a slot the plan adds is not drained: nothing runs in a dir not yet enrolled" do
    Given
    enroll_agent(1, registration: agent_registration(fleet: FLEET, generation: GENERATION))
    registry = BusyRegistry.new(busy: { "box-agent-2" => [true] })
    plan = fleet_plan(families: [agent_family(2)])
    diff = diff_of(plan, registry: registry)
    registry.asks.clear

    When
    applier(registry: registry).apply!(plan: plan, diff: diff, ui: @ui)

    Then
    registry.asks == []
    @verbs.calls == [[:register_slot, "d3mlabs:ai-flow:agent:2", "#{@home}/actions-runner-agent-2", "box-agent-2"]]
  end
end
