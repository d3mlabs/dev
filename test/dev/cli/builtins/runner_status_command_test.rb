# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/cli/builtins/runner_status_command"
require "dev/cli/recorded_role_loader"
require "dev/deps/dependency"
require "dev/deps/image_integration"
require "dev/deps/lockfile_store"
require "dev/environment_image"
require "dev/lifecycle/project_version"
require "dev/runner_discovery"
require "dev/runner_family/id"
require "dev/runner_group_contract"
require "dev/runner_role"
require "dev/runner_user"
require "dev/slot_registration"
require "fileutils"
require "json"
require "pathname"
require "stringio"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::RunnerStatusCommandTest < Minitest::Test
  include SorbetHelper

  # A dev.yml role of a checkout's own: repo-scoped, no group.
  FARM = Dev::RunnerRole::Declaration.new(name: "ue-farm", labels: %w[ue gpu])
  # The same role grouped and pinned to the project's own workflow, its jobs as ue-builder.
  GROUPED_FARM = Dev::RunnerRole::Declaration.new(
    name: "ue-farm", labels: %w[ue gpu], group: "ue-farm", confinement: Dev::RunnerRole::Confinement::CONFINED,
  )
  # A checkout's reference to ai-flow's agent role (dev#701) — an alias
  # for the address d3mlabs/ai-flow:agent — the lock pin of ai-flow at
  # 2.4.1 (what the reach check reads, and whose major names the series
  # the reference reads at: `@v2`), ai-flow's declaration as read there,
  # and the role as a lane borrows it.
  AGENT_REFERENCE = Dev::RunnerRole::Reference.new(name: "agent", declaring_repo: "d3mlabs/ai-flow")
  AGENT_ADDRESS = Dev::RunnerRole::Address.parse("d3mlabs/ai-flow:agent")
  AGENT_AT_V2 = AGENT_ADDRESS.at("v2")
  AI_FLOW_PIN = Dev::Deps::Dependency.new(
    name: "ai-flow", integration: :gh, group: :app, version: "2.4.1", hash: "SHA256=#{"b" * 64}", source: "c0ffee", metadata: { "repo" => "d3mlabs/ai-flow" },
  )
  AI_FLOW_AGENT_DECLARATION = Dev::RunnerRole::Declaration.new(
    name: "agent", labels: %w[ai-ask ai-edit ai-split ai-build ai-learn], group: "ai-flow", confinement: Dev::RunnerRole::Confinement::CONFINED,
  )
  ADDRESSED_AGENT_AT_V2 = Dev::RunnerRole::AddressedDeclaration.new(address: AGENT_AT_V2, repo: AGENT_AT_V2.repo, ref: "v2", version: "2.4.1", declaration: AI_FLOW_AGENT_DECLARATION)
  # ai-flow's own agent role, as its address reads it (plans#95): what a
  # reference at hand resolves to, so an org family is held against the
  # declaring project's contract from the referencing checkout too.
  AI_FLOW_AGENT = ADDRESSED_AGENT_AT_V2.bind
  # roles_at_hand's resolver where no reference is at hand.
  NO_REFERENCES = ->(reference) { raise "no reference expected, got #{reference.name}" }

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

  test "traits: lifecycle section, guarded like any read command, never stamps; one optional id" do
    Given "the builtin"
    command = Dev::Cli::Builtins::RunnerStatusCommand.new

    Expect
    command.category == Dev::Cli::Command::Category::Environment
    command.staleness_exempt? == false
    command.stamps? == false
    command.flags.map(&:name) == ["--check"]
    command.synopsis == "[<id>]"
    command.positionals.map(&:placeholder) == ["<id>"]
    command.positionals.all?(&:optional?)
  end

  # dev#1068: the frame's title is the argument — a family id, a slot's,
  # or any prefix of one.
  test "an id positional narrows the report to it, parsed as a family id" do
    Given
    status = typed_mock(Dev::RunnerStatus)
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(runner_status_factory: ->(_container, _root, _declarations, _ui) { status })

    When
    command.call(args: parsed_args(command, ["d3mlabs:ai-flow:agent:2"]), context: Dev::Cli::ExecutionContext.new(ui: typed_mock(Dev::Ui)))

    Then
    1 * status.report(Dev::RunnerFamily::Id.parse("d3mlabs:ai-flow:agent:2"))
  end

  test "a malformed id is the id's own refusal before the inspector is built" do
    Given
    built = []
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(runner_status_factory: ->(*wiring) { built << wiring })

    When
    command.call(args: parsed_args(command, ["d3mlabs:"]), context: Dev::Cli::ExecutionContext.new(ui: typed_mock(Dev::Ui)))

    Then
    raises Dev::RunnerFamily::Id::MalformedIdError
    built == []
  end

  test "--check with an id is refused: the check is the whole host's posture" do
    Given
    built = []
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(runner_status_factory: ->(*wiring) { built << wiring })

    When
    command.call(args: parsed_args(command, ["--check", "d3mlabs:ai-flow:agent"]), context: Dev::Cli::ExecutionContext.new(ui: typed_mock(Dev::Ui)))

    Then
    error = raises Dev::Cli::Builtins::RunnerStatusCommand::CheckWithIdError
    error.message.include?("--check reads the whole host's posture — it takes no id")
    built == []
  end

  test "tab completes every id and prefix of this host's enrollments offline, the runner user's home scanned too; nothing once a word is typed" do
    Given "an agent slot under the operator's home (its registration record naming the role) and a repo build host under the runner user's"
    home = Dir.mktmpdir("operator-home-")
    runner_home = Dir.mktmpdir("runner-home-")
    agent_dir = write_runner(home, "actions-runner-agent", scope: "d3mlabs", name: "box-agent", pool: "ai-flow")
    registration = Dev::SlotRegistration.new(checkout: nil, repo: "d3mlabs/ai-flow", org: true, role: "agent", repo_given: false, confined_as: nil, dev_version: "0.9.45")
    File.write(File.join(agent_dir, Dev::SlotRegistration::FILE), registration.to_json)
    write_runner(runner_home, "actions-runner-snappy", scope: "JPDuchesne/snappy", name: "JPSFF")
    runner_user = Dev::RunnerUser.new(name: "runner", home_of: ->(_user) { runner_home }, brew: nil, path: "/usr/bin", tap: nil, operator: "human", ui: Dev::NoUi.new(out: StringIO.new))
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(discovery: Dev::RunnerDiscovery.new(home: home), runner_user_factory: ->(_ui) { runner_user })

    Expect
    command.completions([]).sort == [
      "JPDuchesne/snappy", "JPDuchesne/snappy:build-host", "JPDuchesne/snappy:build-host:1",
      "d3mlabs", "d3mlabs:ai-flow", "d3mlabs:ai-flow:agent", "d3mlabs:ai-flow:agent:1",
    ]
    command.completions(["--check"]).empty? == false
    command.completions(["d3mlabs"]) == []

    Cleanup
    FileUtils.rm_rf([home, runner_home])
  end

  test "the default host rule is RunnerUser.for_host, asked for this host's runner user when the completions are read" do
    Given "discovery over an empty home, the host rule intercepted at its platform seam"
    empty_home = Dir.mktmpdir("operator-home-")
    empty_discovery = Dev::RunnerDiscovery.new(home: empty_home)

    When "status is built with every default and its completions read (built here, not in Given: the Then interactions arm before When, and the discovery default is taken at construction — built earlier it scans this machine's home)"
    command = Dev::Cli::Builtins::RunnerStatusCommand.new
    candidates = command.completions([])

    Then "no runner user resolved (a Mac): the operator's home alone is scanned, and it is empty"
    _ * Dev::RunnerDiscovery.new >> empty_discovery
    1 * Dev::RunnerUser.for_host(ui: instance_of(Dev::NoUi)) >> nil
    candidates == []

    Cleanup
    FileUtils.rm_rf(empty_home)
  end

  # dev#571: a job runs `--check` after every `dev up`; the inspector's
  # check is the host's posture alone and raises on drift (the boundary
  # exits 1).
  test "--check runs the inspector's check, not its report" do
    Given "a status factory handing back an inspector that expects check"
    status = typed_mock(Dev::RunnerStatus)
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(runner_status_factory: ->(_container, _root, _declarations, _ui) { status })

    When "running status --check with no project"
    command.call(args: Dev::Cli::ParsedArgs.new(words: ["--check"], switches: ["--check"]), context: Dev::Cli::ExecutionContext.new(ui: typed_mock(Dev::Ui)))

    Then
    1 * status.check
    0 * status.report
  end

  test "a PostureDriftError from --check reaches the boundary unwrapped" do
    Given "an inspector whose check finds drift"
    status = typed_mock(Dev::RunnerStatus)
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(runner_status_factory: ->(_container, _root, _declarations, _ui) { status })

    When
    command.call(args: Dev::Cli::ParsedArgs.new(words: ["--check"], switches: ["--check"]), context: Dev::Cli::ExecutionContext.new(ui: typed_mock(Dev::Ui)))

    Then
    1 * status.check >> raises(Dev::RunnerStatus::PostureDriftError, "host posture: 1 of 2 facts drifted")
    error = raises Dev::RunnerStatus::PostureDriftError
    error.message == "host posture: 1 of 2 facts drifted"
  end

  test "status wires the inspector with the container fact, the checkout's declared roles and the context's Ui (plans#52, dev#657)" do
    Given "a status factory recording its wiring; a checkout declaring ue-farm"
    seen = []
    status = typed_mock(Dev::RunnerStatus)
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(
      runner_status_factory: ->(container_required, project_root, declarations, ui) {
        seen << [container_required, project_root, declarations, ui]
        status
      },
    )
    root = image_checkout
    ui = typed_mock(Dev::Ui)

    When "running status inside a container repo (its lock pins an image)"
    command.call(args: no_args, context: build_context(root: root, ui: ui, runner_roles: { "ue-farm" => FARM }))

    Then "the container fact, the checkout, its declarations and the Ui reach the inspector"
    1 * status.report
    seen == [[true, Pathname.new(root), { "ue-farm" => FARM }, ui]]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "status works projectless (the machine view needs no checkout)" do
    Given "a status factory"
    status = typed_mock(Dev::RunnerStatus)
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(runner_status_factory: ->(_container, _root, _declarations, _ui) { status })

    When "running status with no project"
    command.call(args: no_args, context: Dev::Cli::ExecutionContext.new(ui: typed_mock(Dev::Ui)))

    Then
    1 * status.report
  end

  test "the default factory builds the real inspector" do
    Given "a command with its default wiring"
    status = typed_mock(Dev::RunnerStatus)
    ui = typed_mock(Dev::Ui)
    recorded = Dev::Cli::RecordedRoleLoader.new
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(recorded_role_loader: recorded)

    When "running status outside a checkout"
    command.call(args: no_args, context: Dev::Cli::ExecutionContext.new(ui: ui))

    Then "the construction boundary: no lock, no repo, no roles at hand, the recorded checkouts' reader beside them"
    1 * Dev::RunnerStatus.new(container_required: false, pins: [], repo: nil, roles: {}, recorded_roles: recorded, ui: ui) >> status
    1 * status.report
  end

  test "the default recorded-roles reader is RecordedRoleLoader over the command's role address loader (dev#959)" do
    Given
    status = typed_mock(Dev::RunnerStatus)
    ui = typed_mock(Dev::Ui)
    referenced = Dev::Cli::RoleAddressLoader.new
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(role_address_loader: referenced)

    When
    command.call(args: no_args, context: Dev::Cli::ExecutionContext.new(ui: ui))

    Then
    1 * Dev::RunnerStatus.new(
      container_required: false, pins: [], repo: nil, roles: {},
      recorded_roles: Dev::Cli::RecordedRoleLoader.new(role_address_loader: referenced), ui: ui,
    ) >> status
    1 * status.report
  end

  test "in a checkout the default factory hands the inspector the checkout's repo and its roles bound to it" do
    Given "a checkout at 2.1.0 declaring a grouped ue-farm, with an empty lock"
    root = Pathname.new(Dir.mktmpdir("status-checkout-"))
    File.write(root.join(Dev::Lifecycle::ProjectVersion::FILE_NAME), "2.1.0\n")
    status = typed_mock(Dev::RunnerStatus)
    ui = typed_mock(Dev::Ui)
    recorded = Dev::Cli::RecordedRoleLoader.new
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(recorded_role_loader: recorded)

    When
    command.call(args: no_args, context: build_context(root: root.to_s, ui: ui, runner_roles: { "ue-farm" => GROUPED_FARM }))

    Then "gh names the repo; the declaration binds to it at the checkout's series"
    1 * Dev::RunnerSetup.current_repo >> "d3mlabs/dev"
    1 * Dev::RunnerStatus.new(
      container_required: false, pins: [], repo: "d3mlabs/dev",
      roles: { "ue-farm" => GROUPED_FARM.bind(repo: "d3mlabs/dev", version: "2.1.0") }, recorded_roles: recorded, ui: ui,
    ) >> status
    1 * status.report

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "in a checkout gh cannot name, the default factory hands the inspector no repo and no roles" do
    Given "a checkout at 2.1.0 declaring a grouped ue-farm, with an empty lock"
    root = Pathname.new(Dir.mktmpdir("status-checkout-"))
    File.write(root.join(Dev::Lifecycle::ProjectVersion::FILE_NAME), "2.1.0\n")
    status = typed_mock(Dev::RunnerStatus)
    ui = typed_mock(Dev::Ui)
    recorded = Dev::Cli::RecordedRoleLoader.new
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(recorded_role_loader: recorded)

    When
    command.call(args: no_args, context: build_context(root: root.to_s, ui: ui, runner_roles: { "ue-farm" => GROUPED_FARM }))

    Then "gh is offline; an unresolvable checkout is no repo"
    1 * Dev::RunnerSetup.current_repo >> raises(Dev::RunnerSetup::Error, "could not resolve the repo via gh: offline")
    1 * Dev::RunnerStatus.new(container_required: false, pins: [], repo: nil, roles: {}, recorded_roles: recorded, ui: ui) >> status
    1 * status.report

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "roles_at_hand binds the checkout's declarations to its repo at its VERSION, the group unpinned — its pins are the fleet's" do
    Given "a checkout at 3.4.1"
    root = Pathname.new(Dir.mktmpdir("status-checkout-"))
    File.write(root.join(Dev::Lifecycle::ProjectVersion::FILE_NAME), "3.4.1\n")

    When
    roles = Dev::Cli::Builtins::RunnerStatusCommand.roles_at_hand(
      { "ue-farm" => GROUPED_FARM }, project_root: root, repo: "d3mlabs/cellbound-3d", resolve: NO_REFERENCES,
    )

    Then
    roles.keys == ["ue-farm"]
    roles.fetch("ue-farm") == GROUPED_FARM.bind(repo: "d3mlabs/cellbound-3d", version: "3.4.1")
    roles.fetch("ue-farm").group == Dev::RunnerGroupContract.new(name: "ue-farm")
    roles.fetch("ue-farm").confined?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "roles_at_hand resolves a referenced role as the caller says, the declarations bound beside it (dev#701)" do
    Given "a checkout at 0.1.0 referencing ai-flow's agent and declaring its own farm"
    root = Pathname.new(Dir.mktmpdir("status-checkout-"))
    File.write(root.join(Dev::Lifecycle::ProjectVersion::FILE_NAME), "0.1.0\n")
    resolved = []
    resolve = ->(reference) {
      resolved << reference
      AI_FLOW_AGENT
    }

    When
    roles = Dev::Cli::Builtins::RunnerStatusCommand.roles_at_hand(
      { "agent" => AGENT_REFERENCE, "ue-farm" => FARM }, project_root: root, repo: "d3mlabs/cellbound-3d", resolve: resolve,
    )

    Then
    resolved == [AGENT_REFERENCE]
    roles.keys == ["agent", "ue-farm"]
    roles.fetch("agent") == AI_FLOW_AGENT
    roles.fetch("ue-farm") == FARM.bind(repo: "d3mlabs/cellbound-3d", version: "0.1.0")

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "in a checkout referencing a role, the default factory reads it through the loader at the address the reference aliases, at the series the lock pins ai-flow at; the same lock is what the reach check reads" do
    Given "a checkout pinning ai-flow at 2.4.1 and referencing its agent role"
    root = Pathname.new(Dir.mktmpdir("status-checkout-"))
    File.write(root.join(Dev::Lifecycle::ProjectVersion::FILE_NAME), "0.1.0\n")
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new([AI_FLOW_PIN]))
    pins = Dev::Deps::LockfileStore.new(dir: root).read.pins
    loader = FakeRoleAddressLoader.new(AGENT_AT_V2 => ADDRESSED_AGENT_AT_V2)
    status = typed_mock(Dev::RunnerStatus)
    ui = typed_mock(Dev::Ui)
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(role_address_loader: loader)

    When
    command.call(args: no_args, context: build_context(root: root.to_s, ui: ui, runner_roles: { "agent" => AGENT_REFERENCE }))

    Then "the role at hand is ai-flow's own, its address on it; the loader saw the address at v2, the lock's series"
    1 * Dev::RunnerSetup.current_repo >> "d3mlabs/cellbound-3d"
    1 * Dev::RunnerStatus.new(
      container_required: false, pins: pins, repo: "d3mlabs/cellbound-3d", roles: { "agent" => AI_FLOW_AGENT },
      recorded_roles: Dev::Cli::RecordedRoleLoader.new(role_address_loader: loader), ui: ui,
    ) >> status
    1 * status.report
    pins.length == 1
    loader.loads == [AGENT_AT_V2]

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "--check leaves a referenced role out: GitHub is not asked, so the declaring repo is not read" do
    Given "a factory recording the entries it is handed; a loader that must not be asked"
    seen = []
    status = typed_mock(Dev::RunnerStatus)
    loader = FakeRoleAddressLoader.new({})
    command = Dev::Cli::Builtins::RunnerStatusCommand.new(
      role_address_loader: loader,
      runner_status_factory: ->(_container, _root, entries, _ui) {
        seen << entries
        status
      },
    )

    When
    command.call(
      args: Dev::Cli::ParsedArgs.new(words: ["--check"], switches: ["--check"]),
      context: build_context(runner_roles: { "agent" => AGENT_REFERENCE, "ue-farm" => FARM }),
    )

    Then "the declaration alone reaches the inspector"
    1 * status.check
    seen == [{ "ue-farm" => FARM }]
    loader.loads == []
  end

  test "roles_at_hand outside a checkout, or in one gh cannot name, is empty: a declaration's pins are spelled with the repo (dev#965: no aliases stand in)" do
    Given "a checkout gh cannot name"
    root = Pathname.new(Dir.mktmpdir("status-checkout-"))

    Expect
    Dev::Cli::Builtins::RunnerStatusCommand.roles_at_hand({ "ue-farm" => GROUPED_FARM }, project_root: nil, repo: nil, resolve: NO_REFERENCES) == {}
    Dev::Cli::Builtins::RunnerStatusCommand.roles_at_hand(
      { "ue-farm" => GROUPED_FARM, "agent" => AGENT_REFERENCE }, project_root: root, repo: nil, resolve: NO_REFERENCES,
    ) == {}

    Cleanup
    FileUtils.rm_rf(root)
  end

  private

  def build_context(root: "/tmp/runner-status-test", ui: typed_mock(Dev::Ui), runner_roles: {})
    Dev::Cli::ExecutionContext.new(
      ui: ui,
      project: Dev::Cli::ProjectContext.new(name: "Cellbound3D", root: Pathname.new(root), runner_roles: runner_roles),
    )
  end

  # A checkout whose lock pins one image: the container fact, as the
  # commands read it (ProjectImages#containerized?). The caller removes it.
  def image_checkout
    root = Dir.mktmpdir("runner-image-checkout-")
    pin = Dev::Deps::Dependency.new(
      name: "snappy-linux", integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{"a" * 64}",
      metadata: {
        "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64",
        "platforms" => ["linux/amd64"], "registry" => "ghcr.io/d3mlabs", "apt" => [],
      },
    )
    Dev::Deps::LockfileStore.new(dir: Pathname(root)).write(Dev::Deps::ImageIntegration.new(ui: RecordingUi.new, repository: nil, store: nil).lock(Dev::Deps::Lockfile.new([pin])))
    root
  end

  # A `.runner` record the way config.sh writes it, naming its pool — what
  # the completions read ids from.
  def write_runner(home, dir_name, scope:, name:, pool: nil)
    dir = File.join(home, dir_name)
    FileUtils.mkdir_p(dir)
    record = { "agentId" => 1, "agentName" => name, "gitHubUrl" => "https://github.com/#{scope}" }
    record["poolName"] = pool if pool
    File.write(File.join(dir, ".runner"), "\uFEFF#{JSON.generate(record)}")
    dir
  end
end
