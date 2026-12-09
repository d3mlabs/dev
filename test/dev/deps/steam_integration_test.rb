# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/deps/steam_integration"
require "dev/deps/local_store"
require "dev/deps/dependency"
require "tmpdir"

# SteamIntegration with the SteamCMD provisioning boundary replaced by writing a
# fake appmanifest. Everything else (skip/marker idempotency, buildid
# verification) runs for real against the filesystem.
class FixtureSteamIntegration < Dev::Deps::SteamIntegration
  attr_reader :provision_count

  def initialize(manifest_build:, **kwargs)
    super(**kwargs)
    @manifest_build = manifest_build
    @provision_count = 0
  end

  private

  def provision(dep, server_dir)
    @provision_count += 1
    manifest = server_dir / "steamapps" / "appmanifest_#{dep.metadata["app"]}.acf"
    FileUtils.mkdir_p(manifest.dirname)
    manifest.write(<<~ACF)
      "AppState"
      {
        "appid"  "#{dep.metadata["app"]}"
        "buildid"  "#{@manifest_build}"
      }
    ACF
  end
end unless defined?(FixtureSteamIntegration)

transform!(RSpock::AST::Transformation)
class Dev::Deps::SteamIntegrationTest < Minitest::Test
  def build_dependency(build_id: "15321746")
    Dev::Deps::Dependency.new(
      name: "SatisfactoryServer", integration: :steam, group: :integration,
      version: build_id, hash: nil,
      metadata: { "app" => "1690800", "branch" => "public",
                  "platform" => "linux" },
    )
  end

  def build_integration(dir, manifest_build:, ui: RecordingUi.new)
    FixtureSteamIntegration.new(
      manifest_build: manifest_build,
      repository: nil,
      store: Dev::Deps::LocalStore.new(data_root: dir),
      ui: ui,
    )
  end

  test "the install speaks through the Ui (dev#573): provisioning is a step (SteamCMD owns the terminal), then the fact; a second pass is the fact alone" do
    Given "a steam dependency and a stubbed provisioner, over a recording Ui"
    dir = Dir.mktmpdir("dev-steam-int-test-")
    version_dir = File.join(dir, "steam", "1690800", "15321746")
    dep = build_dependency(build_id: "15321746")
    ui = RecordingUi.new
    integration = build_integration(dir, manifest_build: "15321746", ui: ui)

    When "installing twice"
    integration.install_all([dep])
    integration.install_all([dep])

    Then
    ui.rows == [
      [:step, "Provisioning SatisfactoryServer (app 1690800, build 15321746) into #{version_dir}", 0],
      [:note, "{{v}} SatisfactoryServer@15321746 installed at #{File.join(version_dir, "install")}", 0],
      [:note, "{{v}} SatisfactoryServer@15321746 is installed at #{version_dir}", 0],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "tree_key places a steam depot by identity: ~/.dev/steam/<app>/<buildid>" do
    Given "a locked steam dep"
    dep = build_dependency(build_id: "15321746")

    When "asking where its tree lives"
    key = Dev::Deps::SteamIntegration.tree_key(dep)

    Then "the base is the app id under the steam root, the version the buildid, the marker steam's"
    [key.base, key.version, key.marker, key.platform] ==
      ["~/.dev/steam/1690800", "15321746", Dev::Deps::SteamIntegration::MARKER_FILE, nil]
  end

  test "install_all provisions the depot into the version-keyed dir, verifies, and writes the marker" do
    Given "a steam dependency and a stubbed provisioner"
    dir = Dir.mktmpdir("dev-steam-int-test-")
    tree_dir = File.join(dir, "steam", "1690800")
    dep = build_dependency(build_id: "15321746")
    integration = build_integration(dir, manifest_build: "15321746")

    When "installing"
    integration.install_all([dep])

    Then "the depot + marker land under the identity base/<buildid>/ and no staging remains"
    version_dir = File.join(tree_dir, "15321746")
    integration.provision_count == 1
    File.read(File.join(version_dir, ".dev-steam-build")) == "15321746"
    File.exist?(File.join(version_dir, "install", "steamapps", "appmanifest_1690800.acf"))
    Dir.glob(File.join(tree_dir, ".staging-*")).empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all skips when the version dir already records the locked build" do
    Given "a version dir with a matching marker"
    dir = Dir.mktmpdir("dev-steam-int-test-")
    tree_dir = File.join(dir, "steam", "1690800")
    version_dir = File.join(tree_dir, "15321746")
    FileUtils.mkdir_p(version_dir)
    File.write(File.join(version_dir, ".dev-steam-build"), "15321746")
    dep = build_dependency(build_id: "15321746")
    integration = build_integration(dir, manifest_build: "15321746")

    When "installing again"
    integration.install_all([dep])

    Then
    integration.provision_count == 0

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all provisions a new build alongside the existing one when the locked build changes" do
    Given "an existing version dir for an older build"
    dir = Dir.mktmpdir("dev-steam-int-test-")
    tree_dir = File.join(dir, "steam", "1690800")
    old_dir = File.join(tree_dir, "15000000")
    FileUtils.mkdir_p(old_dir)
    File.write(File.join(old_dir, ".dev-steam-build"), "15000000")
    dep = build_dependency(build_id: "15321746")
    integration = build_integration(dir, manifest_build: "15321746")

    When "installing the new build"
    integration.install_all([dep])

    Then "the new build is published while the old build coexists untouched"
    integration.provision_count == 1
    File.read(File.join(tree_dir, "15321746", ".dev-steam-build")) == "15321746"
    File.read(File.join(old_dir, ".dev-steam-build")) == "15000000"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all raises BuildMismatchError when the installed build differs from the lock" do
    Given "a provisioner that installs a different build than locked"
    dir = Dir.mktmpdir("dev-steam-int-test-")
    tree_dir = File.join(dir, "steam", "1690800")
    dep = build_dependency(build_id: "15321746")
    integration = build_integration(dir, manifest_build: "15999999")

    When "installing"
    integration.install_all([dep])

    Then
    raises Dev::Deps::SteamIntegration::BuildMismatchError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all raises ProvisionError when no appmanifest is produced" do
    Given "a provisioner that writes nothing"
    dir = Dir.mktmpdir("dev-steam-int-test-")
    tree_dir = File.join(dir, "steam", "1690800")
    dep = build_dependency
    integration = Class.new(Dev::Deps::SteamIntegration) do
      def provision(_dep, _server_dir)
        nil
      end
    end.new(
      ui: RecordingUi.new, repository: nil,
      store: Dev::Deps::LocalStore.new(data_root: dir),
    )

    When "installing"
    integration.install_all([dep])

    Then
    raises Dev::Deps::SteamIntegration::ProvisionError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  def pin_with(metadata)
    Dev::Deps::Dependency.new(
      name: "SatisfactoryServer", integration: :steam, group: :integration, version: "15321746", hash: nil,
      metadata: { "app" => "1690800", "branch" => "public" }.merge(metadata),
    )
  end

  test "the depot platform is the pin's one target's, #{target} → SteamCMD's #{expected.inspect}: Steam's spelling lives in the integration's table (dev#837)" do
    Given "a pin locking one target in dev's grammar"
    dir = Dir.mktmpdir("dev-steam-int-test-")
    integration = build_integration(dir, manifest_build: "1")

    When "reading the platform type SteamCMD is forced to"
    result = integration.send(:platform_type, pin_with("targets" => { target => {} }))

    Then
    result == expected

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    target                       | expected
    "SatisfactoryServer-linux64" | "linux"
    "SatisfactoryServer-win64"   | "windows"
    "SatisfactoryServer-macos"   | "macos"
    "SatisfactoryServer"         | "linux"
  end

  test "a pin with no targets block is refused: #{shape} — a relock writes the target" do
    Given "a pin resolved before targets were projected"
    dir = Dir.mktmpdir("dev-steam-int-test-")
    integration = build_integration(dir, manifest_build: "1")

    When "reading the platform type"
    integration.send(:platform_type, pin_with(metadata))

    Then
    e = raises Dev::Deps::SteamIntegration::MissingTargetsError
    e.message == "SatisfactoryServer@15321746 has no locked target — run dev deps update"

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    shape                              | metadata
    "nothing at all"                   | {}
    "the pre-dev#837 platform word"    | { "platform" => "LinuxServer" }
  end

  test "the pin's platform is one fact, read by the install and by the runtime: #{target.inspect} → #{expected.serialize} (dev#851)" do
    Expect "the class answers it without an integration instance"
    Dev::Deps::SteamIntegration.platform_of(pin_with("targets" => { target => {} })) == expected

    Where
    target                       | expected
    "SatisfactoryServer-linux64" | Dev::Lifecycle::Platform::Linux64
    "SatisfactoryServer-win64"   | Dev::Lifecycle::Platform::Win64
    "SatisfactoryServer-macos"   | Dev::Lifecycle::Platform::Macos
    "SatisfactoryServer"         | Dev::Lifecycle::Platform::Linux64
  end

  test "a targets block naming several depots is refused: a steam pin is one depot in one tree" do
    Given "a pin locking two targets"
    dir = Dir.mktmpdir("dev-steam-int-test-")
    integration = build_integration(dir, manifest_build: "1")

    When "reading the platform type"
    integration.send(:platform_type, pin_with("targets" => { "SatisfactoryServer-linux64" => {}, "SatisfactoryServer-win64" => {} }))

    Then
    e = raises Dev::Deps::SteamIntegration::SeveralTargetsError
    e.message == "SatisfactoryServer: a steam pin is one depot, and its lock names SatisfactoryServer-linux64, SatisfactoryServer-win64"

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
