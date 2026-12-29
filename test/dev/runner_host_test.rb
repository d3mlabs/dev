# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/agent/installation"
require "dev/agent/provider"
require "dev/deps/dependency"
require "dev/deps/lockfile_store"
require "dev/engine_provisioner"
require "dev/engine_resources"
require "dev/fleet/host_name"
require "dev/fleet/host_record"
require "dev/host_reach"
require "dev/operator_edge"
require "dev/job_identity"
require "dev/linux_data_root_provisioner"
require "dev/runner_discovery"
require "dev/runner_host"
require "dev/runner_role"
require "dev/runner_user"
require "dev/slot_registration"
require "dev/wsl_runner_host"
require "fileutils"
require "json"
require "pathname"
require "support/recording_ui"
require "tmpdir"

# Dev::RunnerHost — the host convergence behind `dev runner up` and
# register's first step: the engine, the Linux host rule, the WSL side,
# every job identity at hand. Every collaborator is a recording seam; the
# order of events and the frames opened are the shape under test.
transform!(RSpock::AST::Transformation)
class Dev::RunnerHostTest < Minitest::Test
  include SorbetHelper

  HINT = Dev::EngineResources::Hint.new(cpus: 8, memory_gib: 24, disk_gib: 100)

  # The checkout as a test hands it in: a real tmp root (the caller's to
  # make and remove), so the lock the reach check reads is a file.
  def checkout(root:, containerized: false, engine: nil)
    Dev::RunnerHost::Checkout.new(root: Pathname.new(root), engine: engine, containerized: containerized)
  end

  test "off Linux with no checkout and nothing at hand: nothing converges and nothing is framed" do
    Given "a Mac: no runner user, no data root step, no WSL side"
    harness = build_harness(runner_user: nil)

    When
    converged = harness.host.converge!(checkout: nil, job_identities: [])

    Then
    converged.runner_user.nil?
    converged.identities == {}
    harness.events == []
    harness.ui.rows == []
    harness.factory_uis == [harness.ui]

    Cleanup
    harness.remove!
  end

  test "the order the facts depend on each other: engine, host rule, WSL side, each job identity in its own frame, then the agent CLI" do
    Given "a Linux host in a WSL2 distro, a checkout pinning an image with a hint, two identities at hand, a provider configured"
    runner_home = Dir.mktmpdir("runner-home-")
    root = Dir.mktmpdir("runner-host-checkout-")
    runner_user = fake_runner_user(name: "runner", home: runner_home)
    reach = typed_mock(Dev::HostReach)
    harness = build_harness(runner_user: runner_user, data_root: true, wsl: true, reach: reach, agent_provider: provider)
    the_checkout = checkout(root: root, containerized: true, engine: HINT)

    When
    converged = harness.host.converge!(checkout: the_checkout, job_identities: %w[ai-agent ue-builder])

    Then "the engine first, the host rule's four steps framed, the WSL side with the hint, the identities — each converged and given its engine — then the agent CLI as the runner user"
    1 * reach.check!([])
    harness.events == [
      [:engine, 8, 24],
      [:data_root, harness.ui], [:user_converge], [:gh_auth], [:reach],
      [:wsl, HINT],
      [:converge, "ai-agent"], [:engine_up, "ai-agent", 8, 24, 100],
      [:converge, "ue-builder"], [:engine_up, "ue-builder", 8, 24, 100],
      [:agent_cli, "acme", "runner"],
    ]
    harness.ui.rows == [
      [:frame, "Host rule (runner)", 0], [:frame, "Job identity (ai-agent)", 0], [:frame, "Job identity (ue-builder)", 0],
      [:frame, "Agent CLI (ai-agent)", 0],
    ]
    harness.installation_paths == [runner_user.path]
    harness.reach_roots == [the_checkout.root]
    harness.identities == [["ai-agent", "runner", harness.ui, true], ["ue-builder", "runner", harness.ui, true]]
    converged.runner_user == runner_user
    converged.identities.keys == %w[ai-agent ue-builder]

    Cleanup
    harness.remove!
    FileUtils.rm_rf([runner_home, root])
  end

  test "the agent CLI is the confined identity's: a host converging only other identities installs none, whatever is configured" do
    Given
    harness = build_harness(runner_user: nil, agent_provider: provider)

    When
    harness.host.converge!(checkout: nil, job_identities: ["ue-builder"])

    Then
    harness.events == [[:converge, "ue-builder"]]
    harness.ui.rows == [[:frame, "Job identity (ue-builder)", 0]]

    Cleanup
    harness.remove!
  end

  test "on a Mac the agent CLI installs as the operator (no runner user) over this process's PATH" do
    Given
    harness = build_harness(runner_user: nil, agent_provider: provider)

    When
    harness.host.converge!(checkout: nil, job_identities: ["ai-agent"])

    Then
    harness.events == [[:converge, "ai-agent"], [:agent_cli, "acme", nil]]
    harness.installation_paths == [nil]

    Cleanup
    harness.remove!
  end

  test "a host with no agent.provider configured frames the agent CLI, says so, and installs nothing" do
    Given
    harness = build_harness(runner_user: nil, agent_provider: nil)

    When
    harness.host.converge!(checkout: nil, job_identities: ["ai-agent"])

    Then
    harness.events == [[:converge, "ai-agent"]]
    harness.ui.rows == [[:frame, "Job identity (ai-agent)", 0], [:frame, "Agent CLI (ai-agent)", 0], [:note, "{{i}} no agent.provider configured — no agent CLI to install", 1]]

    Cleanup
    harness.remove!
  end

  test "a checkout whose lock pins no image: no engine step, and no identity engine either" do
    Given
    root = Dir.mktmpdir("runner-host-checkout-")
    harness = build_harness(runner_user: nil)

    When
    harness.host.converge!(checkout: checkout(root: root, engine: HINT), job_identities: ["ue-builder"])

    Then
    harness.events == [[:converge, "ue-builder"]]
    harness.identities == [["ue-builder", nil, harness.ui, false]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(root)
  end

  test "the runner user the host rule resolves (a host handed to ci) frames the rule and is what the identity is spawned from" do
    Given
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "ci", home: runner_home)
    harness = build_harness(runner_user: runner_user)

    When
    harness.host.converge!(checkout: nil, job_identities: ["ai-agent"])

    Then
    harness.factory_uis == [harness.ui]
    harness.identities == [["ai-agent", "ci", harness.ui, false]]
    harness.ui.rows.first(2) == [[:frame, "Host rule (ci)", 0], [:frame, "Job identity (ai-agent)", 0]]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  test "without a checkout the host rule converges the user and its login but checks no reach: there is no lock to read" do
    Given
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "runner", home: runner_home)
    harness = build_harness(runner_user: runner_user)

    When
    harness.host.converge!(checkout: nil, job_identities: [])

    Then
    harness.events == [[:user_converge], [:gh_auth]]
    harness.reach_roots == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  # dev#1208: the fleet's `apply` runs this convergence from the
  # management slot's service, as the operator — so on a host that joined
  # a fleet the host rule converges the operator's sudoers edge, after the
  # runner user and its login; a host in no fleet gains no edge.
  test "on a host that joined a fleet the host rule converges the operator's edge over the runner user; a host in no fleet gains none — #{what}" do
    Given
    records_dir = Dir.mktmpdir("fleet-records-")
    runner_home = Dir.mktmpdir("runner-home-")
    records = Dev::Fleet::HostRecord::Store.new(dir: File.join(records_dir, "fleets"))
    if joined
      records.write!(Dev::Fleet::HostRecord.new(fleet: "d3mlabs/fleet", name: Dev::Fleet::HostName.new("box"), registration_id: 41, joined_at: Time.utc(2026, 12, 28)))
    end
    harness = build_harness(runner_user: fake_runner_user(name: "runner", home: runner_home), host_records: records)

    When
    harness.host.converge!(checkout: nil, job_identities: [])

    Then
    harness.events == events

    Cleanup
    harness.remove!
    FileUtils.rm_rf([records_dir, runner_home])

    Where
    what                | joined | events
    "joined a fleet"    | true   | [[:user_converge], [:gh_auth], [:operator_edge, "runner"]]
    "in no fleet"       | false  | [[:user_converge], [:gh_auth]]
  end

  test "the default operator edge is OperatorEdge over the runner user's operator and name, the operator's home and the runner user's, converged when a fleet record is kept" do
    Given "a host that joined a fleet, the host rule answered with a fake, the edge intercepted where the default factory builds it"
    records_dir = Dir.mktmpdir("fleet-records-")
    runner_home = Dir.mktmpdir("runner-home-")
    home = Dir.mktmpdir("operator-home-")
    records = Dev::Fleet::HostRecord::Store.new(dir: File.join(records_dir, "fleets"))
    records.write!(Dev::Fleet::HostRecord.new(fleet: "d3mlabs/fleet", name: Dev::Fleet::HostName.new("box"), registration_id: 41, joined_at: Time.utc(2026, 12, 28)))
    runner_user = fake_runner_user(name: "svc-runner", home: runner_home)
    ui = RecordingUi.new
    edge = typed_mock(Dev::OperatorEdge)
    host = Dev::RunnerHost.new(ui: ui, runner_user_factory: ->(_ui) { runner_user }, data_root_provisioner: nil, wsl_runner_host: nil,
      agent_provider: -> {}, discovery: Dev::RunnerDiscovery.new(home: home), host_records: records)

    When
    host.converge!(checkout: nil, job_identities: [])

    Then
    1 * Dev::OperatorEdge.new(operator: "human", runner_user: "svc-runner", homes: [Dir.home, runner_user.home]) >> edge
    1 * edge.ensure!(ui: ui)

    Cleanup
    FileUtils.rm_rf([records_dir, runner_home, home])
  end

  test "a confined slot's record converges the confined identity — under the runner user's home as under the operator's — so `up` from any directory re-converges what --check holds the host against" do
    Given "no role at hand; a slot under the runner user's home recording ai-agent, one under the operator's recording no identity"
    home = Dir.mktmpdir("operator-home-")
    runner_home = Dir.mktmpdir("runner-home-")
    write_registration(write_runner(runner_home, "actions-runner-agent"), confined_as: "ai-agent")
    write_registration(write_runner(home, "actions-runner-build"), confined_as: nil)
    runner_user = fake_runner_user(name: "runner", home: runner_home)
    harness = build_harness(runner_user: runner_user, home: home)

    When
    converged = harness.host.converge!(checkout: nil, job_identities: [])

    Then
    harness.identities.map(&:first) == %w[ai-agent]
    converged.identities.keys == %w[ai-agent]

    Cleanup
    harness.remove!
    FileUtils.rm_rf([home, runner_home])
  end

  test "a record naming another user as the confined identity is the slot's drift, not a user to converge: ai-agent is converged, once" do
    Given "ai-agent at hand, and a slot whose record names ue-builder (a register that let the host name it)"
    home = Dir.mktmpdir("operator-home-")
    write_registration(write_runner(home, "actions-runner-farm"), confined_as: "ue-builder")
    harness = build_harness(runner_user: nil, home: home)

    When
    converged = harness.host.converge!(checkout: nil, job_identities: ["ai-agent"])

    Then
    harness.identities.map(&:first) == %w[ai-agent]
    converged.identities.keys == %w[ai-agent]

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "a slot with no registration record (enrolled by an older dev) contributes no identity" do
    Given
    home = Dir.mktmpdir("operator-home-")
    write_runner(home, "actions-runner-old")
    harness = build_harness(runner_user: nil, home: home)

    When
    harness.host.converge!(checkout: nil, job_identities: [])

    Then
    harness.identities == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(home)
  end

  test "the host rule refusing — the runner user has no gh login — stops before the WSL side or any identity" do
    Given
    runner_home = Dir.mktmpdir("runner-home-")
    runner_user = fake_runner_user(name: "runner", home: runner_home)
    runner_user.define_singleton_method(:ensure_gh_authenticated!) { raise Dev::RunnerUser::GhLoginRequiredError, "no login" }
    harness = build_harness(runner_user: runner_user, wsl: true)

    When
    harness.host.converge!(checkout: nil, job_identities: ["ai-agent"])

    Then
    raises Dev::RunnerUser::GhLoginRequiredError
    harness.events == [[:user_converge], [:gh_auth]]
    harness.identities == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf(runner_home)
  end

  test "the runner user unable to read the lock (HostReach) stops the same way" do
    Given
    runner_home = Dir.mktmpdir("runner-home-")
    root = Dir.mktmpdir("runner-host-checkout-")
    runner_user = fake_runner_user(name: "runner", home: runner_home)
    reach = typed_mock(Dev::HostReach)
    harness = build_harness(runner_user: runner_user, reach: reach, pins: [gh_pin])

    When
    harness.host.converge!(checkout: checkout(root: root), job_identities: ["ai-agent"])

    Then
    1 * reach.check!([gh_pin]) >> raises(Dev::HostReach::UnreachableError, "cannot read")
    raises Dev::HostReach::UnreachableError
    harness.identities == []

    Cleanup
    harness.remove!
    FileUtils.rm_rf([runner_home, root])
  end

  test "the WSL side refusing (a restart due) stops before any identity: a host that goes down at the next reboot is not one to converge identities on" do
    Given
    restart = Dev::WslRunnerHost::RestartRequiredError.new("wsl --shutdown, then `dev runner up` again")
    harness = build_harness(runner_user: nil, wsl: restart)

    When
    harness.host.converge!(checkout: nil, job_identities: ["ai-agent"])

    Then
    error = raises Dev::WslRunnerHost::RestartRequiredError
    error.equal?(restart)
    harness.events == [[:wsl, nil]]
    harness.identities == []

    Cleanup
    harness.remove!
  end

  test "declared_identities reads the declarations' users, once each, and nothing from a reference (its declaring repo's to say)" do
    Given
    entries = {
      "agent" => Dev::RunnerRole::Declaration.new(name: "agent", labels: ["ai-agent"], confinement: Dev::RunnerRole::Confinement::CONFINED),
      "farm" => Dev::RunnerRole::Declaration.new(name: "farm", labels: ["ue"]),
      "twin" => Dev::RunnerRole::Declaration.new(name: "twin", labels: ["ai-twin"], confinement: Dev::RunnerRole::Confinement::CONFINED),
      "build" => Dev::RunnerRole::Declaration.new(name: "build", labels: ["build"]),
      "lane" => Dev::RunnerRole::Reference.new(name: "lane", declaring_repo: "d3mlabs/ai-flow"),
    }

    Expect
    Dev::RunnerHost.declared_identities(entries) == %w[ai-agent]
    Dev::RunnerHost.declared_identities({}) == []
  end

  test "the default seams are the real collaborators: the lock read from the checkout, HostReach over the runner user, JobIdentity.for_host over the user, the agent provider from the settings and its Installation over the runner user's PATH, the runner user and the Ui" do
    Given "a checkout with one gh pin in its lock, the host rule answering a runner user, the construction boundaries intercepted, the host-probe guard lifted for the settings read"
    guard = allow_host_probes
    root = Dir.mktmpdir("runner-host-checkout-")
    runner_home = Dir.mktmpdir("runner-home-")
    home = Dir.mktmpdir("operator-home-")
    records_dir = Dir.mktmpdir("fleet-records-")
    File.write(File.join(root, "deps.lock"), "gh:\n  UnrealEngine:\n    group: build\n    version: 5.6.1-css-83\n    repo: satisfactorymodding/UnrealEngine\n")
    runner_user = fake_runner_user(name: "svc-runner", home: runner_home)
    ui = RecordingUi.new
    reach = typed_mock(Dev::HostReach)
    identity = typed_mock(Dev::JobIdentity)
    agent_accessor = typed_mock(Dev::Agent::Accessor)
    installation = typed_mock(Dev::Agent::Installation)
    the_lock = Dev::Deps::LockfileStore.new(dir: Pathname(root)).read.pins
    # The two platform seams the host-probe guard refuses are answered off; the rest is the defaults.
    host = Dev::RunnerHost.new(ui: ui, data_root_provisioner: nil, wsl_runner_host: nil, discovery: Dev::RunnerDiscovery.new(home: home),
      host_records: Dev::Fleet::HostRecord::Store.new(dir: File.join(records_dir, "fleets")))

    When
    converged = host.converge!(checkout: checkout(root: root), job_identities: ["ue-builder", "ai-agent"])

    Then
    1 * Dev::RunnerUser.for_host(ui: ui) >> runner_user
    1 * Dev::HostReach.new(identity: runner_user) >> reach
    1 * reach.check!(the_lock)
    1 * Dev::JobIdentity.for_host(user: "ue-builder", runner_user: "svc-runner", ui: ui, containerized: false) >> identity
    1 * Dev::JobIdentity.for_host(user: "ai-agent", runner_user: "svc-runner", ui: ui, containerized: false) >> identity
    2 * identity.converge!
    1 * Dev::Agent::Accessor.new >> agent_accessor
    1 * agent_accessor.configured_provider >> provider
    1 * Dev::Agent::Installation.new(path: runner_user.path) >> installation
    1 * installation.converge!(provider, ui: ui, runner_user: runner_user)
    the_lock.map(&:name) == ["UnrealEngine"]
    converged.identities == { "ue-builder" => identity, "ai-agent" => identity }

    Cleanup
    restore_host_probe_guard(guard)
    FileUtils.rm_rf([root, runner_home, home, records_dir])
  end

  private

  # The dirs the harness made for itself (a home, the fleet records' dir)
  # live under `scratch`, gone with `remove!`.
  Harness = Struct.new(:host, :ui, :events, :factory_uis, :identities, :reach_roots, :installation_paths, :scratch, keyword_init: true) do
    def remove!
      FileUtils.rm_rf(scratch)
    end
  end

  # A RunnerHost over recording seams: the engine step, the data root
  # step (`data_root: true`), the WSL side (`wsl: true`, or the error it
  # raises), the runner user's steps, each identity and the agent CLI's
  # install record into `events`; the runner user factory records the Ui
  # it was handed; the identity factory records who it was asked for;
  # the installation factory records the PATH it was built over;
  # discovery reads a real (tmp) home — the harness's own under its
  # scratch dir unless the test hands one in, as for the fleet records.
  # `agent_provider` is what the layers configure (nil: unconfigured).
  def build_harness(runner_user:, home: nil, data_root: false, wsl: false, reach: nil, pins: [], agent_provider: nil, host_records: nil)
    scratch = Dir.mktmpdir("runner-host-harness-")
    home ||= Dir.mktmpdir("operator-home-", scratch)
    host_records ||= Dev::Fleet::HostRecord::Store.new(dir: File.join(scratch, "fleets"))
    events = []
    factory_uis = []
    identities = []
    reach_roots = []
    installation_paths = []
    ui = RecordingUi.new
    recording_user = runner_user && recording_runner_user(runner_user, events)
    host = Dev::RunnerHost.new(
      ui: ui,
      # The host's fleet records (dev#1208): none unless the test writes some — never this machine's.
      host_records: host_records,
      operator_edge_factory: ->(edge_runner_user) { RecordingOperatorEdge.new(events: events, runner_user: edge_runner_user) },
      runner_user_factory: ->(user_ui) {
        factory_uis << user_ui
        recording_user
      },
      identity_factory: ->(user, runner_user_name, identity_ui, container) {
        identities << [user, runner_user_name, identity_ui, container]
        recorded_identity(user, events)
      },
      engine_provisioner: RecordingEngineProvisioner.new(events: events),
      data_root_provisioner: data_root ? RecordingDataRootProvisioner.new(events: events) : nil,
      wsl_runner_host: wsl ? RecordingWslRunnerHost.new(events: events, failing: wsl.is_a?(Exception) ? wsl : nil) : nil,
      discovery: Dev::RunnerDiscovery.new(home: home),
      pins_reader: ->(root) {
        reach_roots << root
        pins
      },
      reach_factory: ->(_identity) {
        events << [:reach]
        reach || Dev::HostReach.new(identity: runner_user, executor: nil)
      },
      agent_provider: -> { agent_provider },
      agent_installation_factory: ->(path) {
        installation_paths << path
        RecordingInstallation.new(events: events)
      },
    )
    Harness.new(
      host: host, ui: ui, events: events, factory_uis: factory_uis, identities: identities, reach_roots: reach_roots,
      installation_paths: installation_paths, scratch: scratch,
    )
  end

  # The operator's sudoers edge (dev#1208), recording its convergence and
  # the runner user it was built over.
  class RecordingOperatorEdge < Dev::OperatorEdge
    def initialize(events:, runner_user:)
      @events = events
      @runner_user = runner_user
    end

    def ensure!(ui:)
      @events << [:operator_edge, @runner_user.name]
    end
  end

  # The agent CLI's installation, recording the provider and who it was
  # to run as.
  class RecordingInstallation < Dev::Agent::Installation
    def initialize(events:)
      @events = events
    end

    def converge!(provider, ui:, runner_user: nil)
      @events << [:agent_cli, provider.name, runner_user&.name]
    end
  end

  class RecordingEngineProvisioner < Dev::EngineProvisioner
    def initialize(events:)
      @events = events
    end

    def provision!(resources:)
      @events << [:engine, resources&.cpus, resources&.memory_gib]
    end
  end

  # The runner user's two steps, recorded in order around the test's own
  # fake (which may raise from one of them).
  def recording_runner_user(runner_user, events)
    converge = runner_user.method(:converge!)
    auth = runner_user.method(:ensure_gh_authenticated!)
    runner_user.define_singleton_method(:converge!) do
      events << [:user_converge]
      converge.call
    end
    runner_user.define_singleton_method(:ensure_gh_authenticated!) do
      events << [:gh_auth]
      auth.call
    end
    runner_user
  end

  class RecordingDataRootProvisioner < Dev::LinuxDataRootProvisioner
    def initialize(events:)
      @events = events
    end

    def provision!(ui:)
      @events << [:data_root, ui]
    end
  end

  # The WSL side: records the hint it was handed, and raises what a test
  # says it refuses with.
  class RecordingWslRunnerHost < Dev::WslRunnerHost
    def initialize(events:, failing:)
      @events = events
      @failing = failing
    end

    def converge!(resources: nil)
      @events << [:wsl, resources]
      raise @failing if @failing
    end
  end

  # A job identity recording its converge and engine step under its user.
  def recorded_identity(user, events)
    identity = typed_mock(Dev::JobIdentity)
    identity.define_singleton_method(:converge!) { events << [:converge, user] }
    identity.define_singleton_method(:ensure_engine!) do |cpus: nil, memory_gib: nil, disk_gib: nil|
      events << [:engine_up, user, cpus, memory_gib, disk_gib]
    end
    identity
  end

  class FakeRunnerUser < Dev::RunnerUser
    def initialize(name:, home:)
      super(name: name, home_of: ->(_user) { home }, brew: nil, path: "/opt/brew/bin:/usr/bin", tap: nil, operator: "human", ui: RecordingUi.new)
    end

    def converge!; end

    def ensure_gh_authenticated!; end
  end

  def fake_runner_user(name:, home:)
    FakeRunnerUser.new(name: name, home: home)
  end

  # A catalogue row as a deployment might name it.
  def provider
    Dev::Agent::Provider.parse("acme", { "command" => ["acme-agent", "acp"], "install" => "brew install acme-agent" })
  end

  def gh_pin
    Dev::Deps::Dependency.new(name: "UnrealEngine", integration: :gh, group: :build, version: "5.6.1-css-83", hash: nil, metadata: { "repo" => "satisfactorymodding/UnrealEngine" })
  end

  # A .runner record the way config.sh writes it (UTF-8 BOM + JSON).
  def write_runner(home, dir_name, scope: "d3mlabs")
    dir = File.join(home, dir_name)
    FileUtils.mkdir_p(dir)
    record = { "agentId" => 1, "agentName" => dir_name, "poolName" => "Default", "gitHubUrl" => "https://github.com/#{scope}" }
    File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.generate(record)}")
    dir
  end

  def write_registration(dir, confined_as:)
    registration = Dev::SlotRegistration.new(
      checkout: nil, repo: "d3mlabs/plans", org: true, role: "agent", repo_given: false, confined_as: confined_as, dev_version: Dev::Version.current,
    )
    File.write(File.join(dir, Dev::SlotRegistration::FILE), registration.to_json)
  end
end
