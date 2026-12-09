# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cli/builtins/install_deps_command"
require "dev/cli/lock_installer"
require "dev/cli/target_demand"
require "dev/deps/demand"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Cli::Builtins::InstallDepsCommandTest < Minitest::Test
  include SorbetHelper

  SELECTION = Dev::Deps::Selection
  DEMAND = Dev::Deps::Demand

  test "traits: guarded (a lock behind the manifest is told before it installs, dev#831) and stamps on success (the stale install is what it fixes)" do
    Given "the builtin"
    command = build_command

    Expect "the declarative traits"
    command.staleness_exempt? == false
    command.stamps? == true
    !command.hidden?
  end

  test "call installs the whole lock for the project through the lock installer, then runs both hygiene hooks scoped to the project" do
    Given "a command with every collaborator faked"
    root = Pathname.new(Dir.mktmpdir("install-deps-"))
    lock_installer = typed_mock(Dev::Cli::LockInstaller)
    host_service = typed_mock(Dev::HostService)
    command = build_command(lock_installer:, host_service:)
    context = build_context(root)

    When "running dev deps install"
    command.call(args: no_args, context:)

    Then "the install ran as the whole lock, and the hooks received the project in hand"
    1 * lock_installer.install(project: context.project, selection: SELECTION::ALL, ui: context.ui)
    1 * host_service.sync_skills(project_root: root)
    1 * host_service.sync_learnings(project_root: root)

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the hygiene hooks run after the install, never before it" do
    Given "collaborators expecting in order"
    root = Pathname.new(Dir.mktmpdir("install-deps-order-"))
    order = sequence("install before hygiene")
    lock_installer = typed_mock(Dev::Cli::LockInstaller)
    host_service = typed_mock(Dev::HostService)
    # call order: the skills a dependency ships exist only once it is installed
    lock_installer.expects(:install).once.in_sequence(order)
    host_service.expects(:sync_skills).once.in_sequence(order)
    host_service.expects(:sync_learnings).once.in_sequence(order)
    command = build_command(lock_installer:, host_service:)

    When "running dev deps install"
    command.call(args: no_args, context: build_context(root))

    Then "the sequence held"
    true

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "#{words.join(" ")} is read as #{what}" do
    Given
    root = Pathname.new(Dir.mktmpdir("install-deps-flags-"))
    lock_installer = typed_mock(Dev::Cli::LockInstaller)
    host_service = typed_mock(Dev::HostService)
    command = build_command(lock_installer:, host_service:)
    context = build_context(root)

    When "running dev deps install #{words.join(" ")}"
    command.call(args: parsed_args(command, words), context:)

    Then "the installer received the selection the words parse to"
    _ * host_service.sync_skills
    _ * host_service.sync_learnings
    1 * lock_installer.install(project: context.project, selection:, ui: context.ui)

    Cleanup
    FileUtils.rm_rf(root)

    Where
    what                                                | words                                                  | selection
    "the toolchain group alone"                         | ["--group", "build"]                                   | SELECTION.new(groups: [:build])
    "an ordinary group by its own name, not the root"   | ["--group", "app"]                                     | SELECTION.new(groups: [:app])
    "--group=value like --group value"                  | ["--group=project"]                                    | SELECTION.new(groups: [:project])
    "both narrowings — the image bootstrap's install"   | ["--group", "build", "--integration", "brew"]          | SELECTION.new(groups: [:build], integration_types: [:brew])
    "an exclusion"                                      | ["--except", "project"]                                | SELECTION.new(except: [:project])
    "pinned taps, not mistaken for a group"             | ["--group", "build", "--integration", "brew", "--pinned-taps"] | SELECTION.new(groups: [:build], integration_types: [:brew], pinned_taps: true)
  end

  test "--target narrows the install to what the named targets demand, each word kept for the restatement (dev#796)" do
    Given "a project whose tests target demands the test group and the editor's image"
    root = Pathname.new(Dir.mktmpdir("install-deps-target-"))
    lock_installer = typed_mock(Dev::Cli::LockInstaller)
    host_service = typed_mock(Dev::HostService)
    demand = typed_mock(Dev::Cli::TargetDemand)
    resolved = DEMAND.new(groups: { test: [], build: [], project: [] }, pins: [Dev::Deps::PackageId.new(integration: :image, name: "snappy-linux")])
    command = build_command(lock_installer:, host_service:, demand:)
    context = build_context(root)

    When "running dev deps install --target snappy-tests --target snappy-format"
    command.call(args: parsed_args(command, ["--target", "snappy-tests", "--target", "snappy-format"]), context:)

    Then "the demand was resolved over both words at once and the selection carries words and demand"
    _ * host_service.sync_skills
    _ * host_service.sync_learnings
    1 * demand.demand_for(["snappy-tests", "snappy-format"]) >> resolved
    1 * lock_installer.install(
      project: context.project,
      selection: SELECTION.new(targets: ["snappy-tests", "snappy-format"], demand: resolved),
      ui: context.ui,
    )

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "--target on a project with no targets is refused before anything installs" do
    Given "the default demand: no declarations"
    root = Pathname.new(Dir.mktmpdir("install-deps-target-none-"))
    lock_installer = typed_mock(Dev::Cli::LockInstaller)
    command = build_command(lock_installer:)

    When
    command.call(args: parsed_args(command, ["--target", "snappy-tests"]), context: build_context(root))

    Then
    raises(Dev::Cli::TargetDemand::NoTargetsError)
    0 * lock_installer.install

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "inside the container, the install excludes nothing by default (the container owns its data root, ADR-0008) and the host hooks stay off" do
    Given "an inside command"
    root = Pathname.new(Dir.mktmpdir("install-deps-inside-"))
    lock_installer = typed_mock(Dev::Cli::LockInstaller)
    host_service = typed_mock(Dev::HostService)
    command = build_command(lock_installer:, host_service:, inside_container: true)
    context = build_context(root)

    When "running dev deps install with no flags"
    command.call(args: no_args, context:)

    Then "the whole lock is installed, same as on a host — the locked Ruby included, as a brew pin from Linuxbrew"
    1 * lock_installer.install(project: context.project, selection: SELECTION::ALL, ui: context.ui)
    0 * host_service.sync_skills
    0 * host_service.sync_learnings

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "inside the container, an explicit --except is honoured as given" do
    Given "an inside command"
    root = Pathname.new(Dir.mktmpdir("install-deps-inside-except-"))
    lock_installer = typed_mock(Dev::Cli::LockInstaller)
    command = build_command(lock_installer:, inside_container: true)
    context = build_context(root)

    When "running dev deps install --except project"
    command.call(args: parsed_args(command, ["--except", "project"]), context:)

    Then "the user's exclusion is the whole exclusion"
    1 * lock_installer.install(project: context.project, selection: SELECTION.new(except: [:project]), ui: context.ui)

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the default lock installer runs the real install over an empty project" do
    Given "a command with the default installer over an empty project"
    # The empty project keeps the real collaborators inert: the lockfile
    # pins nothing (install dispatches nothing). Only the machine-global
    # boundary — the host service — is faked.
    root = Pathname.new(Dir.mktmpdir("install-deps-default-"))
    host_service = typed_mock(Dev::HostService)
    command = Dev::Cli::Builtins::InstallDepsCommand.new(host_service: host_service)

    When "running dev deps install"
    command.call(args: no_args, context: build_context(root))

    Then "the real install pass writes nothing but the project's own (trusted, empty) .shadowenv.d"
    _ * host_service.sync_skills
    _ * host_service.sync_learnings
    Dir.children(root) == [".shadowenv.d"]
    Dir.children(root / ".shadowenv.d").none? { |entry| entry.end_with?(".lisp") }

    Cleanup
    FileUtils.rm_rf(root)
  end

  private

  # The lock installer and host service are collaborators the command
  # calls; their own tests own the real behaviour, so each test states
  # their answers.
  def build_command(
    lock_installer: typed_mock(Dev::Cli::LockInstaller), host_service: typed_mock(Dev::HostService),
    demand: Dev::Cli::TargetDemand::NONE, inside_container: false
  )
    Dev::Cli::Builtins::InstallDepsCommand.new(lock_installer:, demand:, host_service:, inside_container:)
  end

  def build_context(project_root)
    Dev::Cli::ExecutionContext.new(
      ui: typed_mock(Dev::Ui),
      project: Dev::Cli::ProjectContext.new(name: "TestProject", root: project_root),
    )
  end
end
