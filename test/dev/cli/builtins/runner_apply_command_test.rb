# typed: false
# frozen_string_literal: true

require "test_helper"
require "pathname"
require "tmpdir"
require "support/fleet_fixtures"
require "support/recording_ui"
require "dev/cli/builtins/runner_apply_command"
require "dev/cli/builtins/runner_grant_command"
require "dev/cli/builtins/runner_register_command"
require "dev/cli/builtins/runner_unregister_command"
require "dev/cli/execution_context"
require "dev/cli/fleet_host_reader"
require "dev/cli/plan_role_resolver"
require "dev/fleet/applier"
require "dev/fleet/host_verbs"
require "dev/fleet/slot_service"
require "dev/runner_discovery"
require "dev/runner_registry"
require "dev/slot_registration"

# GitHub for the apply command: every runner online with the agent
# labels, no groups, `busy` as the table says.
class ApplyCommandRegistryFake
  # @param busy [Hash{String => Boolean}] by runner name
  # @param labels [Hash{String => Array<String>}] a runner's labels when not the agent's, by name
  def initialize(busy: {}, labels: {})
    @busy = busy
    @labels = labels
  end

  def find(scope:, name:)
    Dev::RunnerRegistry::Runner.new(id: 1, custom_labels: @labels.fetch(name, ["ai-ask", "ai-edit"]), status: "online", name: name)
  end

  def group(org:, name:)
    nil
  end

  def group_repositories(org:, group_id:)
    []
  end

  def busy?(scope:, name:)
    @busy.fetch(name, false)
  end
end unless defined?(ApplyCommandRegistryFake)

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::RunnerApplyCommandTest < Minitest::Test
  include FleetFixtures
  include ParsedArgsHelper

  # plans#95's verbs, recording each call as `[verb, id]`.
  class RecordingVerbs < Dev::Fleet::HostVerbs
    attr_reader :calls

    def initialize
      super()
      @calls = []
    end

    def register_family(plan:, family:)
      @calls << [:register_family, family.id.to_s]
    end

    def register_slot(plan:, family:, slot:)
      @calls << [:register_slot, slot.id.to_s]
    end

    def unregister(slot:)
      @calls << [:unregister, slot.id.to_s]
    end

    def grant(repo:, group:, revoke:)
      @calls << [revoke ? :revoke : :grant, repo]
    end
  end

  class RecordingService < Dev::Fleet::SlotService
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
  end

  def setup
    @root = Pathname.new(Dir.mktmpdir)
    @home = (@root / "home").to_s
    FileUtils.mkdir_p(@home)
    @ui = RecordingUi.new
    @context = Dev::Cli::ExecutionContext.new(ui: @ui, project: nil)
    @verbs = RecordingVerbs.new
    @service = RecordingService.new
    @factory_calls = []
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def stage(plan)
    dir = @root / "stage"
    dir.mkpath
    (dir / "plan.yml").write(plan.render)
    dir.to_s
  end

  # The command over the host under @home and a GitHub whose `busy` the
  # table says, its applier built from the recorded verbs and service.
  def command(busy: {}, hostname: HOST)
    registry = ApplyCommandRegistryFake.new(busy: busy, labels: { MANAGEMENT_NAME => MANAGEMENT_LABELS })
    reader = Dev::Cli::FleetHostReader.new(
      discovery: Dev::RunnerDiscovery.new(home: @home), registry: registry,
      runner_user_factory: ->(_ui) { nil }, hostname: -> { hostname },
      host_records: Dev::Fleet::HostRecord::Store.new(dir: (@root / "fleets").to_s),
    )
    factory = lambda do |context, enrolled, runner_user, wait|
      @factory_calls << [context, runner_user, wait]
      Dev::Fleet::Applier.new(
        verbs: @verbs, service: @service, registry: registry, enrolled: enrolled, writer: Dev::SlotRegistration::Writer.new,
        wait: wait, sleeper: ->(_seconds) {},
      )
    end
    Dev::Cli::Builtins::RunnerApplyCommand.new(reader: reader, applier_factory: factory)
  end

  def notes
    @ui.rows.select { |kind, _text, _depth| kind == :note }.map { |_kind, text, _depth| text }
  end

  test "traits: a visible Environment leaf taking the archive and --wait, never stamping" do
    Given
    apply = command

    Expect
    apply.hidden? == false
    apply.category == Dev::Cli::Command::Category::Environment
    apply.stamps? == false
    apply.desc.lines.first.strip == "Make this host what a fleet's plan declares, one slot at a time"
    apply.synopsis == "<archive> [--wait <seconds>]"
    apply.positionals.map(&:placeholder) == ["<archive>"]
    apply.flags.map(&:name) == ["--wait"]
    apply.flags.none? { |flag| flag.desc.empty? }
  end

  test "the diff is printed as `plan` prints it, then performed: register for the kept slot and the added one, unregister for the retired lane, the records stamped" do
    Given "the agent at 1.2.0 with one slot and a lane the plan lacks; the plan: two agent slots"
    write_enrollment(@home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow", registration: agent_registration(version: "1.2.0"))
    write_enrollment(@home, "actions-runner-cellbound-3d", scope: "d3mlabs/cellbound-3d", name: "box", registration: lane_registration)
    archive = stage(fleet_plan(families: [agent_family(2)], groups: []))
    apply = command

    When
    apply.call(args: parsed_args(apply, [archive]), context: @context)

    Then "the plan's frame first, then a frame per transition"
    @ui.rows.take(4) == [
      [:frame, "d3mlabs/fleet@2.4.0 on box", 0],
      [:note, MANAGEMENT_ABSENT, 1],
      [:note, "{{!}} amend d3mlabs:ai-flow:agent in place: role ai-flow:agent@1.2.0 → ai-flow:agent@1.3.0; slots 1 → 2; record no fleet → d3mlabs/fleet@2.4.0", 1],
      [:note, "{{x}} retire d3mlabs/cellbound-3d:build-host: 1 slot (box)", 1],
    ]
    @ui.rows.select { |kind, _text, _depth| kind == :frame }.map { |_kind, text, _depth| text } ==
      ["d3mlabs/fleet@2.4.0 on box", "retire d3mlabs/cellbound-3d:build-host", "amend d3mlabs:ai-flow:agent in place"]
    @verbs.calls == [
      [:unregister, "d3mlabs/cellbound-3d:build-host:1"],
      [:register_slot, "d3mlabs:ai-flow:agent:1"],
      [:register_slot, "d3mlabs:ai-flow:agent:2"],
    ]
    @service.calls == [[:stop, "#{@home}/actions-runner-agent"]]
    Dev::SlotRegistration.read("#{@home}/actions-runner-agent").fleet_generation == "d3mlabs/fleet@2.4.0"
    @factory_calls == [[@context, nil, Dev::Fleet::Applier::DEFAULT_WAIT]]
  end

  # dev#1208: the management slot is the deploy's hands, never a family the
  # plan declares — apply leaves it alone and its record unstamped.
  test "the fleet's management slot is neither retired nor amended: only the lane the plan lacks goes" do
    Given "the host joined the fleet; a lane the plan lacks; the plan: one agent slot, nothing enrolled for it"
    management_dir = write_management_enrollment(@home, agent_id: 41)
    write_enrollment(@home, "actions-runner-cellbound-3d", scope: "d3mlabs/cellbound-3d", name: "box", registration: lane_registration)
    archive = stage(fleet_plan(families: [agent_family(1)], groups: []))
    apply = command
    record_before = File.read(File.join(management_dir, Dev::SlotRegistration::FILE))

    When
    apply.call(args: parsed_args(apply, [archive]), context: @context)

    Then
    @ui.rows.take(4) == [
      [:frame, "d3mlabs/fleet@2.4.0 on box", 0],
      [:note, "{{v}} management slot d3mlabs/fleet:fleet:1 (box-fleet) — this deploy's hands", 1],
      [:note, "{{v}} enroll d3mlabs:ai-flow:agent: 1 slot, role ai-flow:agent@1.3.0, confined", 1],
      [:note, "{{x}} retire d3mlabs/cellbound-3d:build-host: 1 slot (box)", 1],
    ]
    @verbs.calls == [
      [:unregister, "d3mlabs/cellbound-3d:build-host:1"],
      [:register_family, "d3mlabs:ai-flow:agent"],
    ]
    File.read(File.join(management_dir, Dev::SlotRegistration::FILE)) == record_before
  end

  test "--wait is handed to the applier in seconds; a value that is not whole seconds is refused" do
    Given
    archive = stage(fleet_plan(families: [], groups: []))
    apply = command

    When
    apply.call(args: parsed_args(apply, [archive, "--wait", "90"]), context: @context)
    malformed = begin
      apply.call(args: parsed_args(apply, [archive, "--wait", "soon"]), context: @context)
    rescue Dev::Cli::Builtins::RunnerApplyCommand::MalformedWaitError => e
      e
    end

    Then
    @factory_calls.map(&:last) == [90]
    malformed.message == '--wait takes whole seconds, got "soon"'
  end

  test "a slot still busy at the end of its wait is left, the rest applied, and the error names it so the exit is non-zero" do
    Given "slot 1 busy throughout; the plan moves the role under slots 1 and 2"
    write_enrollment(@home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow", registration: agent_registration(version: "1.2.0"))
    write_enrollment(@home, "actions-runner-agent-2", scope: "d3mlabs", name: "box-agent-2", pool: "ai-flow", registration: agent_registration(version: "1.2.0"))
    archive = stage(fleet_plan(families: [agent_family(2)], groups: []))
    apply = command(busy: { "box-agent" => true })

    When
    apply.call(args: parsed_args(apply, [archive, "--wait", "30"]), context: @context)

    Then
    e = raises(Dev::Fleet::Applier::SlotsBusyError)
    e.message.start_with?("1 slot still busy after 30s, left as it was: d3mlabs:ai-flow:agent:1")
    @verbs.calls == [[:register_slot, "d3mlabs:ai-flow:agent:2"]]
    notes.include?("{{x}} slot 1 (box-agent) still busy after 30s — left as it is")
  end

  test "a host the plan does not declare is refused after the plan's frame, nothing applied" do
    Given
    write_enrollment(@home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow", registration: agent_registration)
    archive = stage(fleet_plan)
    apply = command(hostname: "elsewhere")

    When
    apply.call(args: parsed_args(apply, [archive]), context: @context)

    Then
    e = raises(Dev::Fleet::Applier::UndeclaredHostError)
    e.message.start_with?("elsewhere is not in d3mlabs/fleet@2.4.0's plan — the fleet declares hosts: box")
    @verbs.calls == []
    @ui.rows.first == [:frame, "d3mlabs/fleet@2.4.0 on elsewhere", 0]
  end

  test "the archive positional is required" do
    Given
    apply = command

    When
    apply.call(args: parsed_args(apply, []), context: @context)

    Then
    e = raises(Dev::Cli::Builtins::RunnerApplyCommand::UnnamedArchiveError)
    e.message == "dev runner apply takes the fleet's archive: `dev runner apply <archive>`"
  end

  test "a plan of a schema this dev does not read is refused naming `dev up`, before the host is touched" do
    Given
    dir = @root / "newer"
    dir.mkpath
    (dir / "plan.yml").write("schema: 3\ngeneration: {}\n")
    apply = command

    When
    apply.call(args: parsed_args(apply, [dir.to_s]), context: @context)

    Then
    e = raises(Dev::Fleet::Plan::UnknownSchemaError)
    e.message == "the plan is schema 3, and this dev reads schema 2 — a newer dev wrote it; run `dev up` on this host"
    @factory_calls == []
  end

  test "the production applier factory binds plans#95's builtins; the register it builds per family reads the plan's role" do
    Given "the builtins over fake host seams, and a family's resolver"
    register_factory = Dev::Cli::Builtins::RunnerApplyCommand.register_factory(runner_host_factory: ->(_ui) { raise "not built here" }, runner_user_factory: ->(_ui) { nil })
    factory = Dev::Cli::Builtins::RunnerApplyCommand.applier_factory(
      register_factory: register_factory, unregister: Dev::Cli::Builtins::RunnerUnregisterCommand.new, grant: Dev::Cli::Builtins::RunnerGrantCommand.new,
    )
    enrolled = Dev::Fleet::Enrolled::Reader.new(discovery: Dev::RunnerDiscovery.new(home: @home), registry: ApplyCommandRegistryFake.new)
    resolver = Dev::Cli::PlanRoleResolver.new(plan: fleet_plan, family: agent_family(2))

    When
    applier = factory.call(@context, enrolled, nil, 120)
    register = register_factory.call(resolver)

    Then
    applier.is_a?(Dev::Fleet::Applier)
    register.is_a?(Dev::Cli::Builtins::RunnerRegisterCommand)
  end
end
