# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/runner_up_command"
require "dev/cli/execution_context"
require "dev/cli/role_address_loader"
require "dev/deps/dependency"
require "dev/deps/lockfile_store"
require "dev/engine_resources"
require "dev/runner_host"
require "dev/runner_role"
require "dev/runner_user"
require "dev/ui"
require "dev/wsl_runner_host"
require "fileutils"
require "pathname"
require "support/recording_ui"
require "tmpdir"

# `dev runner up` — the operator's host convergence, as a builtin: what it
# hands the RunnerHost (the checkout, the identities at hand), and that a
# refusal of the host's bubbles out as the exit status. The
# convergence itself is Dev::RunnerHost's (runner_host_test).
transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::RunnerUpCommandTest < Minitest::Test
  include SorbetHelper

  HINT = Dev::EngineResources::Hint.new(cpus: 8, memory_gib: 24)
  AGENT = Dev::RunnerRole::Declaration.new(name: "agent", labels: ["ai-ask"], confinement: Dev::RunnerRole::Confinement::CONFINED)
  FARM = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu], confinement: Dev::RunnerRole::Confinement::CONFINED)
  BUILD = Dev::RunnerRole::Declaration.new(name: "build", labels: ["build"])
  LANE = Dev::RunnerRole::Reference.new(name: "lane", declaring_repo: "d3mlabs/ai-flow")
  LANE_DECLARATION = Dev::RunnerRole::Declaration.new(name: "lane", labels: ["ai-lane"], confinement: Dev::RunnerRole::Confinement::CONFINED)
  LANE_PIN = Dev::Deps::Dependency.new(name: "ai-flow", integration: :gh, group: :build, version: "2.0.0", hash: nil, metadata: { "repo" => "d3mlabs/ai-flow" })
  # The reference read at the series the lock pins ai-flow at, and at ai-flow's own series when the lock pins nothing from it.
  LANE_AT_V2 = LANE.address.at("v2")
  LANE_READ_AT_V2 = Dev::RunnerRole::AddressedDeclaration.new(address: LANE_AT_V2, repo: LANE_AT_V2.repo, ref: "v2", version: "2.0.0", declaration: LANE_DECLARATION)
  LANE_READ_AT_OWN_SERIES = Dev::RunnerRole::AddressedDeclaration.new(address: LANE.address, repo: LANE.address.repo, ref: "v3", version: "3.1.0", declaration: LANE_DECLARATION)

  class << self
    # The runner user a host handed to `ci` resolves (RunnerUser.for_host),
    # as the usage reads it: a name, no host probed. Class-level, as a
    # Where table's cells are evaluated in class scope.
    def ci_identity
      Dev::RunnerUser.new(name: "ci", home_of: ->(_user) { nil }, brew: nil, path: "/usr/bin", tap: nil, operator: "human", ui: RecordingUi.new)
    end
  end

  test "outside a checkout: the host is converged for what the enrollments record alone" do
    Given
    harness = build_harness

    When
    harness.command.call(args: no_args, context: Dev::Cli::ExecutionContext.new(ui: harness.ui))

    Then
    harness.calls == [{ checkout: nil, job_identities: [] }]
    harness.host_uis == [harness.ui]
  end

  test "up takes no flags: the runner user is the rule's, and a flag naming one is refused as unknown" do
    Given
    harness = build_harness

    When
    parsed_args(harness.command, ["--as", "ci"])

    Then
    error = raises Dev::Cli::FlagVocabulary::UnknownFlagError
    error.message.include?("--as")
    harness.command.flags == []
  end

  test "in a checkout: its root, its hint and whether its lock pins an image reach the host, with every declared identity once" do
    Given "a checkout pinning no image, declaring agent and ue-farm confined, a build host, and agent's twin"
    harness = build_harness
    root = Dir.mktmpdir("runner-up-checkout-")
    roles = { "agent" => AGENT, "ue-farm" => FARM, "build" => BUILD, "twin" => Dev::RunnerRole::Declaration.new(name: "twin", labels: ["ai-twin"], confinement: Dev::RunnerRole::Confinement::CONFINED) }
    context = checkout_context(harness.ui, root: root, engine: HINT, runner_roles: roles)

    When
    harness.command.call(args: no_args, context: context)

    Then
    harness.calls.length == 1
    harness.calls.first.fetch(:checkout).serialize == { "root" => Pathname.new(root), "engine" => HINT, "containerized" => false }
    harness.calls.first.fetch(:job_identities) == %w[ai-agent]
    harness.loads == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a referenced role's confinement is read at its address, at the series the lock pins the declaring project at, and its identity converged" do
    Given
    harness = build_harness(references: { LANE_AT_V2 => LANE_READ_AT_V2 }, pins: [LANE_PIN])
    root = Dir.mktmpdir("runner-up-checkout-")
    context = checkout_context(harness.ui, root: root, runner_roles: { "build" => BUILD, "lane" => LANE })

    When
    harness.command.call(args: no_args, context: context)

    Then
    harness.loads == [LANE_AT_V2]
    harness.pins_roots == [Pathname.new(root)]
    harness.calls.first.fetch(:job_identities) == %w[ai-agent]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a checkout with no reference reads no lock for one: gh is never asked" do
    Given
    harness = build_harness
    root = Dir.mktmpdir("runner-up-checkout-")
    context = checkout_context(harness.ui, root: root, runner_roles: { "build" => BUILD })

    When
    harness.command.call(args: no_args, context: context)

    Then
    harness.pins_roots == []
    harness.calls.first.fetch(:job_identities) == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a referenced role the lock pins nothing from is read at the declaring project's own series: the bare address" do
    Given
    harness = build_harness(references: { LANE.address => LANE_READ_AT_OWN_SERIES }, pins: [])
    root = Dir.mktmpdir("runner-up-checkout-")
    context = checkout_context(harness.ui, root: root, runner_roles: { "lane" => LANE })

    When
    harness.command.call(args: no_args, context: context)

    Then
    harness.loads == [LANE.address]
    harness.calls.first.fetch(:job_identities) == %w[ai-agent]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a referenced role the lock pins at a version of no series is refused with the reason: there is no series tag to read it at" do
    Given
    commit_pin = Dev::Deps::Dependency.new(name: "ai-flow", integration: :gh, group: :build, version: "0123abc", hash: nil, metadata: { "repo" => "d3mlabs/ai-flow" })
    harness = build_harness(references: {}, pins: [commit_pin])
    root = Dir.mktmpdir("runner-up-checkout-")
    context = checkout_context(harness.ui, root: root, runner_roles: { "lane" => LANE })

    When
    harness.command.call(args: no_args, context: context)

    Then
    raises Dev::RunnerRole::Reference::PinNamesNoSeriesError
    harness.loads == []
    harness.calls == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the host's refusal — a WSL restart due — is the verb's: nothing swallows it, the message names the sequence" do
    Given
    restart = Dev::WslRunnerHost::RestartRequiredError.new("systemd was enabled; wsl --shutdown, then `dev runner up` again")
    harness = build_harness(failing: restart)

    When
    harness.command.call(args: no_args, context: Dev::Cli::ExecutionContext.new(ui: harness.ui))

    Then
    error = raises Dev::WslRunnerHost::RestartRequiredError
    error.equal?(restart)
  end

  test "the usage carries the summary, the four facts, the runner-user rule spelled for this host, the login line, the restart sequence and the no-bounce promise — #{what}" do
    Given
    command = Dev::Cli::Builtins::RunnerUpCommand.new(runner_user_factory: ->(_ui) { runner_user })

    When
    desc = command.desc

    Then
    desc.lines.fetch(0).chomp == "Converge this machine as a runner host: engine, host rule, WSL side, job identities"
    desc.include?("`dev runner register` runs it as its first step")
    desc.include?("status --check`, red on a host fact in a job's log, names it as the remedy")
    desc.include?("sudo -iu #{spelled} gh auth login --with-token")
    desc.include?("`sudo -iu #{spelled} brew ...`")
    desc.include?("(here: #{spelled})")
    desc.include?("the runner user is `runner` by rule:")
    !desc.include?("--as")
    desc.include?("`wsl --shutdown` from Windows, `Start-ScheduledTask -TaskName")
    desc.include?("then `dev runner up` again")
    desc.include?("Up touches no slot: no service is bounced")
    command.flags == []

    Where
    what                     | runner_user | spelled
    "a host handed to ci"    | ci_identity | "ci"
    "no runner user (a Mac)" | nil         | "runner"
  end

  # --- plumbing ---------------------------------------------------------

  test "the default seams are the real collaborators: RunnerHost built over the Ui, the lock read from the checkout for a reference" do
    Given "a checkout whose lock pins ai-flow at 2.0.0 and references a role from it; the host intercepted at its construction (its own defaults probe the platform), the reference's read answered off gh"
    root = Dir.mktmpdir("runner-up-checkout-")
    File.write(File.join(root, "deps.lock"), "gh:\n  ai-flow:\n    group: build\n    version: 2.0.0\n    repo: d3mlabs/ai-flow\n")
    the_lock = Dev::Deps::LockfileStore.new(dir: Pathname.new(root)).read.pins
    loader = FakeRoleAddressLoader.new(LANE_AT_V2 => LANE_READ_AT_V2)
    host = typed_mock(Dev::RunnerHost)
    context = checkout_context(RecordingUi.new, root: root, runner_roles: { "build" => BUILD, "lane" => LANE })

    When
    Dev::Cli::Builtins::RunnerUpCommand.new(role_address_loader: loader).call(args: no_args, context: context)

    Then "the host was built over the context's Ui and asked for the referenced role's confined identity; the address the reference was read at is the series of the file's pin"
    1 * Dev::RunnerHost.new(ui: context.ui) >> host
    1 * host.converge!(checkout: responds_with(:root, Pathname.new(root)), job_identities: %w[ai-agent]) >> Dev::RunnerHost::Converged.new(runner_user: nil, identities: {})
    loader.loads == [LANE_AT_V2]
    the_lock.map(&:name) == ["ai-flow"]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the default host rule is RunnerUser.for_host, asked for this host's runner user when the usage is spelled" do
    Given "up with every default, the host rule intercepted at its platform seam"
    command = Dev::Cli::Builtins::RunnerUpCommand.new

    When
    desc = command.desc

    Then "no runner user resolved (a Mac): the rule's default stands in"
    1 * Dev::RunnerUser.for_host(ui: instance_of(Dev::NoUi)) >> nil
    desc.include?("(here: runner)")
  end

  private

  Harness = Struct.new(:command, :ui, :calls, :host_uis, :loads, :pins_roots, keyword_init: true)

  # The verb over a recording host: each converge! call's arguments, the
  # Ui the host was built over, which addresses the role loader was asked,
  # which roots the lock was read from.
  def build_harness(references: {}, pins: [], failing: nil)
    calls = []
    host_uis = []
    pins_roots = []
    ui = RecordingUi.new
    loader = FakeRoleAddressLoader.new(references)
    command = Dev::Cli::Builtins::RunnerUpCommand.new(
      runner_host_factory: ->(host_ui) {
        host_uis << host_ui
        RecordingRunnerHost.new(ui: host_ui, calls: calls, failing: failing)
      },
      role_address_loader: loader,
      pins_reader: ->(root) {
        pins_roots << root
        pins
      },
    )
    Harness.new(command: command, ui: ui, calls: calls, host_uis: host_uis, loads: loader.loads, pins_roots: pins_roots)
  end

  # The checkout's +root+ is the caller's: it makes the dir and removes it.
  def checkout_context(ui, root:, engine: nil, runner_roles: {})
    Dev::Cli::ExecutionContext.new(
      ui: ui,
      project: Dev::Cli::ProjectContext.new(name: "snappy", root: Pathname.new(root), engine: engine, runner_roles: runner_roles),
    )
  end

  # A host that records what it was asked to converge and converges
  # nothing — or refuses as a test says.
  class RecordingRunnerHost < Dev::RunnerHost
    def initialize(ui:, calls:, failing:)
      @ui = ui
      @calls = calls
      @failing = failing
    end

    def converge!(checkout:, job_identities:)
      @calls << { checkout: checkout, job_identities: job_identities }
      raise @failing if @failing

      Dev::RunnerHost::Converged.new(runner_user: nil, identities: {})
    end
  end

  # The role address loader's seam: answers each address with the
  # addressed declaration a test canned for it and records what it was
  # asked. gh is never reached.
  class FakeRoleAddressLoader < Dev::Cli::RoleAddressLoader
    attr_reader :loads

    def initialize(answers)
      super()
      @answers = answers
      @loads = []
    end

    def load(address)
      @loads << address
      @answers.fetch(address)
    end
  end
end
