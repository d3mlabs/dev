# typed: false
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "json"
require "tmpdir"
require "support/fleet_fixtures"
require "support/host_probe_guard_helper"
require "support/parsed_args_helper"
require "support/recording_ui"
require "dev/cli/builtins/runner_join_command"
require "dev/cli/execution_context"
require "dev/fleet/host_record"
require "dev/fleet/service_context"
require "dev/job_gh_token"
require "dev/operator_edge"
require "dev/platform"
require "dev/runner_discovery"
require "dev/runner_registry"
require "dev/runner_setup"
require "dev/runner_setup_config"
require "dev/runner_user"
require "dev/slot_registration"

# GitHub for join: the fleet repo's runners by label (`carrying`), the
# operator's pre-flight probe (`find` — refused at scopes listed), and
# the removals `--replace` makes, recorded.
class JoinRegistryFake
  attr_reader :removed, :probes

  # @param carrying [Array<Dev::RunnerRegistry::Runner>] what `host-<name>` is carried by
  # @param refused [Array<String>] scopes the login cannot list runners at
  def initialize(carrying: [], refused: [])
    @carrying = carrying
    @refused = refused
    @removed = []
    @probes = []
  end

  def find(scope:, name:)
    @probes << [scope, name]
    raise Dev::RunnerRegistry::QueryError, "could not list at #{scope}: gh: Must have admin rights to Repository. (HTTP 403)" if @refused.include?(scope)

    nil
  end

  def carrying(scope:, label:)
    @probes << [scope, label]
    @carrying
  end

  def remove!(scope:, runner_id:)
    @removed << [scope, runner_id]
  end
end unless defined?(JoinRegistryFake)

# The enrollment step as join sees it: `run` leaves what config.sh leaves
# — the dir with its `.runner` under the given agent id — and records the
# wiring it was built with.
class JoinSetupFake
  attr_reader :runs

  # @param agent_id [Integer] the registration id GitHub gives the slot
  def initialize(agent_id: 41)
    @agent_id = agent_id
    @runs = []
    @dir = nil
  end

  def build(config, fleet, service_user, host_name, ui)
    @dir = config.dir
    @fleet = fleet
    @name = config.name
    @runs << [:built, config, fleet, service_user, host_name, ui]
    self
  end

  def run
    @runs << [:run]
    FileUtils.mkdir_p(@dir)
    record = { "agentId" => @agent_id, "agentName" => @name, "gitHubUrl" => "https://github.com/#{@fleet}" }
    File.write(File.join(@dir, ".runner"), "\uFEFF#{JSON.generate(record)}")
  end

  def resolve_dir
    @dir
  end
end unless defined?(JoinSetupFake)

# Records what a collaborator was asked; raises what it was built to.
class JoinRecorder
  attr_reader :calls

  def initialize(error: nil)
    @error = error
    @calls = []
  end

  def ensure!(**kwargs)
    @calls << [:ensure!, kwargs]
    raise @error if @error
  end

  def check!
    @calls << [:check!]
    raise @error if @error
  end
end unless defined?(JoinRecorder)

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::RunnerJoinCommandTest < Minitest::Test
  include FleetFixtures
  include HostProbeGuardHelper
  include ParsedArgsHelper
  include SorbetHelper

  NOW = Time.utc(2026, 12, 28, 20, 15, 0)
  HOST_PATH = "/opt/brew/bin:/usr/bin"

  def setup
    @root = Pathname.new(Dir.mktmpdir)
    @home = (@root / "home").to_s
    FileUtils.mkdir_p(@home)
    @records = Dev::Fleet::HostRecord::Store.new(dir: (@root / "fleets").to_s)
    @ui = RecordingUi.new
    @context = Dev::Cli::ExecutionContext.new(ui: @ui, project: nil)
    @setup = JoinSetupFake.new
    @edge = JoinRecorder.new
    @token = JoinRecorder.new
    @session = JoinRecorder.new
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def runner_user
    Dev::RunnerUser.new(
      name: "runner", home_of: ->(_user) { "/home/runner" }, brew: nil, path: HOST_PATH, owner_of: ->(_path) { "runner" },
      tap: nil, operator: "jpd", ui: RecordingUi.new,
    )
  end

  # The command over fakes: a Mac by default (no runner user), Linux with
  # `runner_user:`; the home and the records under @root.
  def command(registry: JoinRegistryFake.new, runner_user: nil, session: @session, host_os: "darwin")
    Dev::Cli::Builtins::RunnerJoinCommand.new(
      registry: registry,
      refresher: ->(_scope) { raise "never" },
      runner_user_factory: ->(_ui) { runner_user },
      runner_setup_factory: ->(config, fleet, service_user, host_name, ui) { @setup.build(config, fleet, service_user, host_name, ui) },
      discovery: Dev::RunnerDiscovery.new(home: @home),
      host_records: @records,
      registration_writer: Dev::SlotRegistration::Writer.new,
      service_context_factory: ->(_runner_dir) { session },
      operator_edge_factory: ->(_runner_user) { @edge },
      job_token_factory: ->(_ui) { @token },
      operator: "jpd",
      home: @home,
      host_os: host_os,
      clock: -> { NOW },
    )
  end

  def join(command, *words)
    command.call(args: parsed_args(command, words), context: @context)
  end

  def slot_dir
    File.join(@home, "actions-runner-fleet-d3mlabs-fleet")
  end

  test "traits: a visible Environment leaf taking the fleet, --as and --replace, never stamping" do
    Given
    join = command

    Expect
    join.hidden? == false
    join.category == Dev::Cli::Command::Category::Environment
    join.stamps? == false
    join.desc.lines.first.strip == "Join a fleet: enroll its management slot on this host, named by the fleet"
    join.synopsis == "<owner/fleet> --as <name> [--replace]"
    join.positionals.map(&:placeholder) == ["<fleet>"]
    join.flags.map(&:name) == ["--as", "--replace"]
    join.flags.none? { |flag| flag.desc.empty? }
  end

  test "on a Mac, join enrolls <fleet>:fleet:1 under `fleet` and `host-<name>`, repo-scoped, as the operator; gives the slot the jobs' token; tries the job's session; writes the slot's record and the host's" do
    Given
    registry = JoinRegistryFake.new

    When
    join(command(registry: registry), "d3mlabs/fleet", "--as", "jpd-mbp")

    Then "the pre-flight probed the fleet's runners, then the name's holders; the setup was built for the management role at the fleet repo, " \
         "the slot named <name>-fleet in the per-fleet dir, svc.sh's own user (launchd: the operator); the Mac's credential, no sudoers edge; " \
         "the job's session tried; the slot's record is the management shape; the host's record names the fleet, the name, the registration id read back and the time"
    registry.probes == [["d3mlabs/fleet", ""], ["d3mlabs/fleet", "host-jpd-mbp"]]
    @setup.runs == [
      [:built, Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.management(labels: ["fleet", "host-jpd-mbp"]), dir: slot_dir, name: "jpd-mbp-fleet", replace: false),
       "d3mlabs/fleet", nil, "jpd-mbp", @ui],
      [:run],
    ]
    @token.calls == [[:ensure!, { runner_dir: slot_dir }]]
    @edge.calls == []
    @session.calls == [[:check!]]
    Dev::SlotRegistration.read(slot_dir) == management_registration
    @records.read("d3mlabs/fleet") == Dev::Fleet::HostRecord.new(fleet: "d3mlabs/fleet", name: Dev::Fleet::HostName.new("jpd-mbp"), registration_id: 41, joined_at: NOW)
    @ui.rows == [[:note, "{{v}} jpd-mbp joined d3mlabs/fleet: d3mlabs/fleet:fleet:1 (jpd-mbp-fleet, registration 41) runs as jpd — the fleet's deploy applies its plan here", 0]]
  end

  test "on Linux, the unit runs as the operator and the operator's sudoers edge is written; no token step" do
    When
    join(command(runner_user: runner_user, host_os: "linux"), "d3mlabs/fleet", "--as", "jpd-mbp")

    Then
    @setup.runs.fetch(0).fetch(3) == "jpd"
    @edge.calls == [[:ensure!, { ui: @ui }]]
    @token.calls == []
    @session.calls == [[:check!]]
    @records.read("d3mlabs/fleet").name == Dev::Fleet::HostName.new("jpd-mbp")
  end

  test "the fleet positional is required" do
    When
    join(command)

    Then
    e = raises(Dev::Cli::Builtins::RunnerJoinCommand::UnnamedFleetError)
    e.message == "dev runner join takes the fleet repo: `dev runner join <owner/fleet> --as <name>`"
  end

  test "a fleet that is not an owner/repo is refused" do
    When
    join(command, "d3mlabs", "--as", "jpd-mbp")

    Then
    raises(Dev::EnrolledRunner::MalformedRepoError)
  end

  test "without --as join refuses naming the flag: the fleet names its hosts" do
    When
    join(command, "d3mlabs/fleet")

    Then
    e = raises(Dev::Cli::Builtins::RunnerJoinCommand::UnnamedHostError)
    e.message == "dev runner join names the host for the fleet: pass `--as <name>` (a GitHub label, e.g. --as jpd-mbp)"
    @setup.runs == []
  end

  test "a name that is not a GitHub label is refused before GitHub is asked" do
    Given
    registry = JoinRegistryFake.new

    When
    join(command(registry: registry), "d3mlabs/fleet", "--as", "jpd mbp")

    Then
    e = raises(Dev::Fleet::HostName::NotALabelError)
    e.message == "\"jpd mbp\" cannot be a host's name — a fleet's host name is a GitHub label: letters, digits, `-`, `_` and `.`"
    registry.probes == []
  end

  test "a login that cannot read the fleet's runners is refused before anything is enrolled, naming join" do
    Given
    registry = JoinRegistryFake.new(refused: ["d3mlabs/fleet"])

    When
    join(command(registry: registry), "d3mlabs/fleet", "--as", "jpd-mbp")

    Then
    e = raises(Dev::OperatorAccess::RefusedError)
    e.message.include?("your gh login cannot read d3mlabs/fleet's runners")
    e.message.end_with?("then re-run dev runner join.")
    @setup.runs == []
  end

  test "a host-<name> another registration at the fleet carries is refused naming the holder — its name, id, status and labels" do
    Given
    holder = Dev::RunnerRegistry::Runner.new(id: 17, custom_labels: ["fleet", "host-jpd-mbp"], status: "offline", name: "jpd-mbp-fleet")
    registry = JoinRegistryFake.new(carrying: [holder])

    When
    join(command(registry: registry), "d3mlabs/fleet", "--as", "jpd-mbp")

    Then
    e = raises(Dev::Cli::Builtins::RunnerJoinCommand::HostNameHeldError)
    e.message == "host-jpd-mbp at d3mlabs/fleet is carried by 'jpd-mbp-fleet' (id 17, offline, labels fleet,host-jpd-mbp) — " \
      "another host's registration, or one this host lost; pass --replace to take jpd-mbp over"
    registry.removed == []
    @setup.runs == []
    @records.all == []
  end

  test "--replace removes every holder at the fleet, saying so, then enrolls with config.sh's --replace" do
    Given
    holders = [
      Dev::RunnerRegistry::Runner.new(id: 17, custom_labels: ["fleet", "host-jpd-mbp"], status: "offline", name: "jpd-mbp-fleet"),
      Dev::RunnerRegistry::Runner.new(id: 23, custom_labels: ["fleet", "host-jpd-mbp"], status: "online", name: "other-fleet"),
    ]
    registry = JoinRegistryFake.new(carrying: holders)

    When
    join(command(registry: registry), "d3mlabs/fleet", "--as", "jpd-mbp", "--replace")

    Then
    registry.removed == [["d3mlabs/fleet", 17], ["d3mlabs/fleet", 23]]
    @ui.rows.take(2) == [
      [:note, "{{!}} --replace: removing 'jpd-mbp-fleet' (id 17) at d3mlabs/fleet, which carried host-jpd-mbp", 0],
      [:note, "{{!}} --replace: removing 'other-fleet' (id 23) at d3mlabs/fleet, which carried host-jpd-mbp", 0],
    ]
    @setup.runs.fetch(0).fetch(1).replace == true
    @records.read("d3mlabs/fleet").registration_id == 41
  end

  test "a holder under this host's own registration is a re-join: it proceeds in the slot's dir without --replace, and the record is rewritten" do
    Given "the slot already enrolled here under registration 41, and the fleet listing it"
    write_enrollment(@home, "actions-runner-fleet-d3mlabs-fleet", scope: "d3mlabs/fleet", name: "jpd-mbp-fleet", registration: management_registration, agent_id: 41)
    @records.write!(Dev::Fleet::HostRecord.new(fleet: "d3mlabs/fleet", name: Dev::Fleet::HostName.new("jpd-mbp"), registration_id: 41, joined_at: Time.utc(2025, 1, 1)))
    own = Dev::RunnerRegistry::Runner.new(id: 41, custom_labels: ["fleet", "host-jpd-mbp"], status: "online", name: "jpd-mbp-fleet")
    registry = JoinRegistryFake.new(carrying: [own])

    When
    join(command(registry: registry), "d3mlabs/fleet", "--as", "jpd-mbp")

    Then
    registry.removed == []
    @setup.runs.fetch(0).fetch(1).dir == slot_dir
    @records.read("d3mlabs/fleet").joined_at == NOW
  end

  # The defaults the composition root leaves in place, each intercepted
  # where the default factory builds it: the host rule, the setup at the
  # fleet repo as the operator, the edge over the operator's home and the
  # runner user's, the session over the slot's dir and the OS read at the
  # call (the one probe, lifted for this test). A re-join, so the slot's
  # dir and its record are already what config.sh leaves.
  test "the default wiring is RunnerUser.for_host, RunnerSetup at the fleet repo, OperatorEdge over both homes and ServiceContext over the slot's dir and the OS read at the call" do
    Given
    guard = allow_host_probes
    write_enrollment(@home, "actions-runner-fleet-d3mlabs-fleet", scope: "d3mlabs/fleet", name: "jpd-mbp-fleet", registration: management_registration, agent_id: 41)
    setup = typed_mock(Dev::RunnerSetup)
    edge = typed_mock(Dev::OperatorEdge)
    session = typed_mock(Dev::Fleet::ServiceContext)
    config = Dev::RunnerSetupConfig.new(role: Dev::RunnerRole.management(labels: ["fleet", "host-jpd-mbp"]), dir: slot_dir, name: "jpd-mbp-fleet", replace: false)
    join = Dev::Cli::Builtins::RunnerJoinCommand.new(
      registry: JoinRegistryFake.new, refresher: ->(_scope) { raise "never" }, discovery: Dev::RunnerDiscovery.new(home: @home),
      host_records: @records, operator: "jpd", home: @home, clock: -> { NOW },
    )

    When
    join(join, "d3mlabs/fleet", "--as", "jpd-mbp")

    Then
    1 * Dev::RunnerUser.for_host(ui: @ui) >> runner_user
    1 * Dev::RunnerSetup.new(config: config, repo: "d3mlabs/fleet", org: false, service_user: "jpd", host_name: "jpd-mbp", ui: @ui) >> setup
    1 * setup.run
    1 * setup.resolve_dir >> slot_dir
    1 * Dev::OperatorEdge.new(operator: "jpd", runner_user: "runner", homes: [Dir.home, "/home/runner"]) >> edge
    1 * edge.ensure!(ui: @ui)
    1 * Dev::Platform.os >> "linux"
    1 * Dev::Fleet::ServiceContext.new(runner_dir: slot_dir, operator: "jpd", home: @home, host_os: "linux") >> session
    1 * session.check!
    @records.read("d3mlabs/fleet") == Dev::Fleet::HostRecord.new(fleet: "d3mlabs/fleet", name: Dev::Fleet::HostName.new("jpd-mbp"), registration_id: 41, joined_at: NOW)

    Cleanup
    restore_host_probe_guard(guard)
  end

  test "on a Mac the default wiring gives the slot JobGhToken over the Ui, and the record's time is the clock's now" do
    Given "a re-join with default factories, the host rule answering no runner user, the token and the session intercepted"
    write_enrollment(@home, "actions-runner-fleet-d3mlabs-fleet", scope: "d3mlabs/fleet", name: "jpd-mbp-fleet", registration: management_registration, agent_id: 41)
    token = typed_mock(Dev::JobGhToken)
    session = typed_mock(Dev::Fleet::ServiceContext)
    before = Time.now.floor # the record keeps whole seconds
    join = Dev::Cli::Builtins::RunnerJoinCommand.new(
      registry: JoinRegistryFake.new, refresher: ->(_scope) { raise "never" }, discovery: Dev::RunnerDiscovery.new(home: @home),
      runner_setup_factory: ->(config, fleet, service_user, host_name, ui) { @setup.build(config, fleet, service_user, host_name, ui) },
      service_context_factory: ->(_runner_dir) { session }, host_records: @records, operator: "jpd", home: @home, host_os: "darwin",
    )

    When
    join(join, "d3mlabs/fleet", "--as", "jpd-mbp")

    Then
    1 * Dev::RunnerUser.for_host(ui: @ui) >> nil
    1 * Dev::JobGhToken.new(ui: @ui) >> token
    1 * token.ensure!(runner_dir: slot_dir)
    1 * session.check!
    @setup.runs.fetch(0).fetch(3).nil?
    @records.read("d3mlabs/fleet").joined_at.between?(before, Time.now)
  end

  test "the job's session failing — dev or gh as the service runs them — stops join before any record is written" do
    Given
    failing = JoinRecorder.new(error: Dev::Fleet::ServiceContext::ServiceContextError.new("`gh auth status` fails in the management slot's service session"))

    When
    join(command(session: failing), "d3mlabs/fleet", "--as", "jpd-mbp")

    Then
    e = raises(Dev::Fleet::ServiceContext::ServiceContextError)
    e.message == "`gh auth status` fails in the management slot's service session"
    @setup.runs.map(&:first) == [:built, :run]
    Dev::SlotRegistration.read(slot_dir).nil?
    @records.all == []
  end

  test "a dir recording no registration after the enrollment is refused naming it" do
    Given "a setup whose run leaves no .runner"
    @setup = Class.new(JoinSetupFake) do
      def run
        @runs << [:run]
        FileUtils.mkdir_p(@dir)
      end
    end.new

    When
    join(command, "d3mlabs/fleet", "--as", "jpd-mbp")

    Then
    e = raises(Dev::Cli::Builtins::RunnerJoinCommand::RegistrationUnreadError)
    e.message == "#{slot_dir} records no registration after the enrollment — nothing to write into the host's fleet record"
    @records.all == []
  end

  test "two fleets on one host are two joins: two slots in two dirs, two records" do
    When
    join(command, "d3mlabs/fleet", "--as", "jpd-mbp")
    @setup = JoinSetupFake.new(agent_id: 9)
    join(command, "acme/fleet", "--as", "mac-1")

    Then
    File.exist?(File.join(@home, "actions-runner-fleet-d3mlabs-fleet", ".runner"))
    File.exist?(File.join(@home, "actions-runner-fleet-acme-fleet", ".runner"))
    @records.all.map { |record| [record.fleet, record.name.to_s, record.registration_id] } == [["acme/fleet", "mac-1", 9], ["d3mlabs/fleet", "jpd-mbp", 41]]
  end
end
