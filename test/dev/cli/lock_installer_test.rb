# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/cli/execution_context"
require "dev/cli/lock_installer"
require "dev/deps"
require "dev/deps/activation_check"
require "dev/deps/demand"
require "dev/deps/dependency"
require "dev/deps/dependency_target_selection"
require "dev/deps/installer"
require "dev/deps/local_store"
require "dev/deps/lockfile"
require "dev/deps/lockfile_store"
require "dev/deps/registry"
require "dev/deps/selection"
require "dev/lifecycle/platform"
require "dev/shadowenv_trust"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Cli::LockInstallerTest < Minitest::Test
  include SorbetHelper

  GEM_DEP = Dev::Deps::Dependency.new(name: "rake", integration: :bundler, group: :project, version: "13.0.0", hash: nil, metadata: {})
  BREW_BUILD_DEP = Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "4.4.3", hash: nil, metadata: {})
  RUBY_DEP = Dev::Deps::Dependency.new(name: "ruby", integration: :ruby, group: :project, version: "4.0.6", hash: nil, metadata: {})

  test "install trusts the project's shadowenv for this user before any integration runs — trust is the user's, not the files'" do
    Given "a trust collaborator and an installer both expecting, in order"
    root = Pathname.new(Dir.mktmpdir("lock-installer-trust-"))
    lock(root, gem_dep)
    order = sequence("trust before install")
    trust = typed_mock(Dev::ShadowenvTrust)
    installer = typed_mock(Dev::Deps::Installer)
    # call order: the integrations spawn under the project's shadowenv, which refuses a directory this user has not yet trusted
    trust.expects(:ensure!).with(project_root: root).once.in_sequence(order)
    installer.expects(:install).once.in_sequence(order)
    lock_installer = build_lock_installer(installer:, trust:)

    When
    lock_installer.install(project: project(root), selection: Dev::Deps::Selection::ALL, ui: RecordingUi.new)

    Then "the sequence held"
    true

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "install runs the installer for the detected env/host inside the selection it was handed" do
    Given
    root = Pathname.new(Dir.mktmpdir("lock-installer-"))
    lock(root, gem_dep, brew_build_dep)
    installer = typed_mock(Dev::Deps::Installer)
    trust = typed_mock(Dev::ShadowenvTrust)
    lock_installer = build_lock_installer(installer:, trust:)
    selection = Dev::Deps::Selection.new(groups: [:build], integration_types: [:brew])

    When
    lock_installer.install(project: project(root), selection:, ui: RecordingUi.new)

    Then
    _ * trust.ensure! >> true
    1 * installer.install(
      env: Dev::Deps.detect_env,
      environment: Dev::Deps::Environment::Host.new(os: Dev::Deps.detect_host.to_sym), selection:,
    )

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "install names the environment it runs in: the image this machine was provisioned from, else this OS's host (dev#875)" do
    Given "a project lock and a #{what}"
    root = Pathname.new(Dir.mktmpdir("lock-installer-"))
    lock(root, gem_dep)
    marker = root / "environment"
    File.write(marker, "name=app-linux\ndigest=#{"a" * 64}\n") if provisioned
    installer = typed_mock(Dev::Deps::Installer)
    trust = typed_mock(Dev::ShadowenvTrust)
    lock_installer = Dev::Cli::LockInstaller.new(
      installer_factory: ->(_lockfile, _integrations, _ui) { installer },
      shadowenv_trust: trust,
      host_environment: Dev::HostEnvironment.new(path: marker.to_s),
    )

    When
    lock_installer.install(project: project(root), selection: Dev::Deps::Selection::ALL, ui: RecordingUi.new)

    Then
    _ * trust.ensure! >> true
    1 * installer.install(env: Dev::Deps.detect_env, environment:, selection: Dev::Deps::Selection::ALL)

    Cleanup
    FileUtils.rm_rf(root)

    Where
    what                                 | provisioned | environment
    "machine provisioned from app-linux" | true        | Dev::Deps::Environment::Image.new(name: "app-linux")
    "bare host"                          | false       | Dev::Deps::Environment::Host.new(os: Dev::Deps.detect_host.to_sym)
  end

  test "install builds the installer over the project's lockfile, the host integration set and the Ui handed in (dev#573)" do
    Given "a factory that records its inputs"
    root = Pathname.new(Dir.mktmpdir("lock-installer-wiring-"))
    lock(root, gem_dep)
    installer = typed_mock(Dev::Deps::Installer)
    factory_inputs = []
    trust = typed_mock(Dev::ShadowenvTrust)
    lock_installer = Dev::Cli::LockInstaller.new(
      installer_factory: ->(lockfile, integrations, ui) {
        factory_inputs << [lockfile, integrations, ui]
        installer
      },
      shadowenv_trust: trust,
    )
    ui = RecordingUi.new

    When
    lock_installer.install(project: project(root), selection: Dev::Deps::Selection::ALL, ui:)

    Then "the installer got the project-rooted lockfile, every installing type and the Ui the run speaks through"
    _ * trust.ensure! >> true
    _ * installer.install
    lockfile, integrations, given_ui = factory_inputs.fetch(0)
    lockfile.is_a?(Dev::Deps::Lockfile)
    lockfile.pins.map(&:name) == ["rake"]
    integrations.keys.sort == Dev::Deps::Registry.host_integrations(
      project_root: root, project_name: "TestProject", store: Dev::Deps::LocalStore.new(data_root: root.to_s), ui:, pin_taps: false,
    ).keys.sort
    integrations.key?(:bundler)
    integrations.key?(:brew)
    given_ui.equal?(ui)

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "a pinned-taps selection puts the brew integration in pinned mode" do
    Given "a factory that records its integrations"
    root = Pathname.new(Dir.mktmpdir("lock-installer-pinned-"))
    installer = typed_mock(Dev::Deps::Installer)
    factory_inputs = []
    trust = typed_mock(Dev::ShadowenvTrust)
    lock_installer = Dev::Cli::LockInstaller.new(
      installer_factory: ->(lockfile, integrations, ui) {
        factory_inputs << [lockfile, integrations, ui]
        installer
      },
      shadowenv_trust: trust,
    )

    When
    lock_installer.install(project: project(root), selection: Dev::Deps::Selection.new(pinned_taps: true), ui: RecordingUi.new)

    Then
    _ * trust.ensure! >> true
    _ * installer.install
    _, integrations, _ = factory_inputs.fetch(0)
    integrations.fetch(:brew).pin_taps?

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "the ficsit integration fetches the targets for the platform this host executes and the ones the ask's targets build for, per group (dev#839, dev#878)" do
    Given "a factory that records its integrations, and an ask whose target consumes the root group for win64"
    root = Pathname.new(Dir.mktmpdir("lock-installer-targets-"))
    installer = typed_mock(Dev::Deps::Installer)
    factory_inputs = []
    trust = typed_mock(Dev::ShadowenvTrust)
    lock_installer = Dev::Cli::LockInstaller.new(
      installer_factory: ->(lockfile, integrations, ui) {
        factory_inputs << [lockfile, integrations, ui]
        installer
      },
      shadowenv_trust: trust,
    )
    demand = Dev::Deps::Demand.new(groups: { project: [Dev::Lifecycle::Platform::Win64] })

    When
    lock_installer.install(project: project(root), selection: Dev::Deps::Selection.new(targets: ["snappy-win64"], demand:), ui: RecordingUi.new)

    Then "the selection is this host's platform, then the demand's per group"
    _ * trust.ensure! >> true
    _ * installer.install
    _, integrations, _ = factory_inputs.fetch(0)
    integrations.fetch(:ficsit).target_selection == Dev::Deps::DependencyTargetSelection.new(
      platforms: [Dev::Lifecycle::Platform.for_host_os(Dev::Deps.detect_host)], groups: { project: [Dev::Lifecycle::Platform::Win64] },
    )

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "after the install, the pins it covered — the selection's — go to the activation check, which probes the interpreters among them (dev#948)" do
    Given
    root = Pathname.new(Dir.mktmpdir("lock-installer-"))
    lock(root, gem_dep, brew_build_dep, ruby_dep)
    installer = typed_mock(Dev::Deps::Installer)
    trust = typed_mock(Dev::ShadowenvTrust)
    check = typed_mock(Dev::Deps::ActivationCheck)
    roots = []
    factory = ->(project_root) { roots << project_root && check }
    lock_installer = build_lock_installer(installer:, trust:, activation_check: factory)

    When
    lock_installer.install(project: project(root), selection:, ui: RecordingUi.new)

    Then
    _ * trust.ensure! >> true
    1 * installer.install(env: Dev::Deps.detect_env, environment: Dev::Deps::Environment::Host.new(os: Dev::Deps.detect_host.to_sym), selection:)
    1 * check.check!(probed)
    roots == [root]

    Cleanup
    FileUtils.rm_rf(root)

    Where
    selection                                                | probed
    Dev::Deps::Selection::ALL                                | [GEM_DEP, BREW_BUILD_DEP, RUBY_DEP]
    Dev::Deps::Selection.new(groups: [:build])               | [BREW_BUILD_DEP]
    Dev::Deps::Selection.new(integration_types: [:bundler])  | [GEM_DEP]
  end

  test "an install that fails is reported as the install's failure; the activation is not probed over a tree that did not install" do
    Given
    root = Pathname.new(Dir.mktmpdir("lock-installer-"))
    lock(root, ruby_dep)
    installer = typed_mock(Dev::Deps::Installer)
    trust = typed_mock(Dev::ShadowenvTrust)
    check = typed_mock(Dev::Deps::ActivationCheck)
    trust.stubs(:ensure!)
    installer.stubs(:install).raises(Dev::Deps::Installer::InstallFailedError, ["ruby: boom"])
    lock_installer = build_lock_installer(installer:, trust:, activation_check: ->(_root) { check })

    When
    lock_installer.install(project: project(root), selection: Dev::Deps::Selection::ALL, ui: RecordingUi.new)

    Then
    0 * check.check!
    raises(Dev::Deps::Installer::InstallFailedError)

    Cleanup
    FileUtils.rm_rf(root)
  end

  private

  # A bare host: no /etc/dev/environment marker, whatever this machine has.
  # The activation check is a stub unless a test is about it: these tests
  # install into a tmpdir no interpreter was activated in.
  def build_lock_installer(installer:, trust:, activation_check: ->(_root) { typed_mock(Dev::Deps::ActivationCheck).tap { |check| check.stubs(:check!) } })
    Dev::Cli::LockInstaller.new(
      installer_factory: ->(_lockfile, _integrations, _ui) { installer },
      shadowenv_trust: trust,
      host_environment: Dev::HostEnvironment.new(path: "/nonexistent/dev/environment"),
      activation_check:,
    )
  end

  # Writes a real deps.lock under the project root — the lockfile is a
  # file contract, not a boundary to fake.
  def lock(root, *deps)
    Dev::Deps::LockfileStore.new(dir: root).write(Dev::Deps::Lockfile.new(deps))
  end

  def gem_dep
    GEM_DEP
  end

  def brew_build_dep
    BREW_BUILD_DEP
  end

  def ruby_dep
    RUBY_DEP
  end

  def project(root)
    Dev::Cli::ProjectContext.new(name: "TestProject", root:)
  end
end
