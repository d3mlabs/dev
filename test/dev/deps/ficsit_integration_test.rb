# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/fake_ficsit_client"
require "support/recording_ui"
require "dev/deps/dependency_target_selection"
require "dev/deps/ficsit_integration"
require "dev/deps/ficsit_repository"
require "dev/deps/local_store"
require "dev/deps/dependency"
require "digest"
require "tmpdir"

# FicsitIntegration with the curl download boundary replaced by copying a
# pre-built fixture zip, keyed by the URL the forge answered. Everything
# else (the forge's answer through a FakeFicsitClient, SHA256 verification,
# cache.store, skip-when-cached) runs for real against the filesystem.
class FixtureFicsitIntegration < Dev::Deps::FicsitIntegration
  attr_reader :downloads

  def initialize(fixtures:, **kwargs)
    super(**kwargs)
    @fixtures = fixtures
    @downloads = []
  end

  private

  def download(link, dest)
    @downloads << link
    FileUtils.cp(@fixtures.fetch(link), dest)
  end
end unless defined?(FixtureFicsitIntegration)

transform!(RSpock::AST::Transformation)
class Dev::Deps::FicsitIntegrationTest < Minitest::Test
  MOD_ID = "abc123"
  VERSION_ID = "CzPqe1eeMDoBUw"
  WIN_LINK = "https://api.ficsit.app/v1/version/#{VERSION_ID}/Windows/download".freeze
  WIN_SERVER_LINK = "https://api.ficsit.app/v1/version/#{VERSION_ID}/WindowsServer/download".freeze
  LIN_LINK = "https://api.ficsit.app/v1/version/#{VERSION_ID}/LinuxServer/download".freeze
  PLATFORM = Dev::Lifecycle::Platform
  SELECTION = Dev::Deps::DependencyTargetSelection

  # Write a fixture zip with deterministic bytes and return [path, "SHA256=…"].
  def build_fixture(dir, name, payload)
    path = File.join(dir, name)
    File.binwrite(path, payload)
    [path, "SHA256=#{Digest::SHA256.hexdigest(payload)}"]
  end

  # An SML pin as the resolver mints it: a `targets:` block keyed in dev's grammar, a hash each.
  def build_dependency(targets)
    Dev::Deps::Dependency.new(
      name: "SML", integration: :ficsit, group: :app,
      version: "3.12.0", hash: nil,
      metadata: { "mod_id" => MOD_ID, "targets" => targets },
    )
  end

  # An SML pin as a lock written before dev#837 carries it: `platforms:` keyed by SMR's names.
  def build_retired_dependency(platforms)
    Dev::Deps::Dependency.new(
      name: "SML", integration: :ficsit, group: :app,
      version: "3.12.0", hash: nil,
      metadata: { "mod_id" => MOD_ID, "platforms" => platforms },
    )
  end

  # SMR's answer to the install's download query: SML 3.12.0 for its three targets.
  def forge_client
    FakeFicsitClient.new({
      "GetVersionDownload" => {
        "getMod" => {
          "version" => {
            "id" => VERSION_ID,
            "targets" => [
              { "targetName" => "Windows", "link" => "/v1/version/#{VERSION_ID}/Windows/download" },
              { "targetName" => "WindowsServer", "link" => "/v1/version/#{VERSION_ID}/WindowsServer/download" },
              { "targetName" => "LinuxServer", "link" => "/v1/version/#{VERSION_ID}/LinuxServer/download" },
            ],
          },
        },
      },
    })
  end

  def build_integration(dir, fixtures:, ui: RecordingUi.new, target_selection: SELECTION::ALL, client: forge_client)
    FixtureFicsitIntegration.new(
      ui: ui, fixtures: fixtures, target_selection: target_selection,
      repository: Dev::Deps::FicsitRepository.new(ui: RecordingUi.new, client:), store: Dev::Deps::LocalStore.new(data_root: dir),
    )
  end

  def cache_key(target, hash)
    Dev::Deps::FicsitIntegration.cache_key(name: "SML", version: "3.12.0", target: target, hash: hash)
  end

  test "install_all downloads, verifies, and caches every locked target when the selection is every target" do
    Given "an SML dep locked for the client and the Linux server"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    lin_path, lin_hash = build_fixture(dir, "lin.zip", "linux-mod-bytes")
    dep = build_dependency(
      "SML-win64" => { "hash" => win_hash },
      "SML-server-linux64" => { "hash" => lin_hash },
    )
    integration = build_integration(dir, fixtures: { WIN_LINK => win_path, LIN_LINK => lin_path })

    When "installing"
    integration.install_all([dep])

    Then "both zips are cached under the shared key scheme, keyed by SMR's spelling as every cached zip has been"
    store = Dev::Deps::LocalStore.new(data_root: dir)
    !store.blob(cache_key(Dev::Deps::FicsitTarget::Windows, win_hash)).nil?
    !store.blob(cache_key(Dev::Deps::FicsitTarget::LinuxServer, lin_hash)).nil?
    integration.downloads == [WIN_LINK, LIN_LINK]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the install asks ficsit.app where each fetched target is, by the pin's mod id and version, and curls the answer (dev#835)" do
    Given "an SML dep locked for the Linux server alone, a lock with no link in it"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    lin_path, lin_hash = build_fixture(dir, "lin.zip", "linux-mod-bytes")
    dep = build_dependency("SML-server-linux64" => { "hash" => lin_hash })
    client = forge_client
    integration = build_integration(dir, fixtures: { LIN_LINK => lin_path }, client:)

    When "installing"
    integration.install_all([dep])

    Then "one download query named (mod_id, version); the Linux server's link was the one curled"
    client.calls.map { |call| [call.operation, call.variables] } == [["GetVersionDownload", { modId: MOD_ID, version: "3.12.0" }]]
    integration.downloads == [LIN_LINK]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a lock written before dev#835 still carries a link beside each hash: it is not read, the forge is asked" do
    Given "an SML pin whose link points where ficsit.app no longer serves the zip"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    stale_link = "https://api.ficsit.app/v1/version/rotated/Windows/download"
    dep = build_dependency("SML-win64" => { "hash" => win_hash, "link" => stale_link })
    integration = build_integration(dir, fixtures: { WIN_LINK => win_path })

    When "installing"
    integration.install_all([dep])

    Then "the zip was fetched from where ficsit.app says it is today, and cached"
    integration.downloads == [WIN_LINK]
    !Dev::Deps::LocalStore.new(data_root: dir).blob(cache_key(Dev::Deps::FicsitTarget::Windows, win_hash)).nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the install selects from the universal lock: a target is fetched for the platform this environment executes or an asked target builds for, the rest stay in the lock (dev#839)" do
    Given "an SML dep locked for its three targets, installing on a Linux host with no win64 build in the ask"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    win_server_path, win_server_hash = build_fixture(dir, "win-server.zip", "windows-server-mod-bytes")
    lin_path, lin_hash = build_fixture(dir, "lin.zip", "linux-mod-bytes")
    dep = build_dependency(
      "SML-win64" => { "hash" => win_hash },
      "SML-server-win64" => { "hash" => win_server_hash },
      "SML-server-linux64" => { "hash" => lin_hash },
    )
    ui = RecordingUi.new
    integration = build_integration(
      dir, ui: ui, fixtures: { WIN_LINK => win_path, WIN_SERVER_LINK => win_server_path, LIN_LINK => lin_path },
      target_selection: SELECTION.new(platforms: [PLATFORM::Linux64]),
    )

    When "installing"
    integration.install_all([dep])

    Then "the Linux server zip is cached and the two win64 zips are not; one note per pin says what was left and what the install is for"
    store = Dev::Deps::LocalStore.new(data_root: dir)
    !store.blob(cache_key(Dev::Deps::FicsitTarget::LinuxServer, lin_hash)).nil?
    store.blob(cache_key(Dev::Deps::FicsitTarget::Windows, win_hash)).nil?
    store.blob(cache_key(Dev::Deps::FicsitTarget::WindowsServer, win_server_hash)).nil?
    integration.downloads == [LIN_LINK]
    ui.rows == [
      [
        :note,
        "{{i}} SML@3.12.0: SML-win64, SML-server-win64 left in the lock — " \
          "this install fetches targets for linux64; `dev up --target <t>` for a target that builds for another",
        0,
      ],
      [:step, "Downloading SML@3.12.0 (SML-server-linux64)", 0],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a target an asked dev.yml target builds for is fetched where it does not execute: the client zip on a Linux build host (dev#839)" do
    Given "an SML dep locked for the client and the Linux server, a Linux install whose ask builds for win64"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    lin_path, lin_hash = build_fixture(dir, "lin.zip", "linux-mod-bytes")
    dep = build_dependency(
      "SML-win64" => { "hash" => win_hash },
      "SML-server-linux64" => { "hash" => lin_hash },
    )
    ui = RecordingUi.new
    integration = build_integration(
      dir, ui: ui, fixtures: { WIN_LINK => win_path, LIN_LINK => lin_path },
      target_selection: SELECTION.for(executes: PLATFORM::Linux64, demand: Dev::Deps::Demand.new(platforms: [PLATFORM::Win64])),
    )

    When "installing"
    integration.install_all([dep])

    Then "both zips are cached and nothing is noted as left"
    integration.downloads == [WIN_LINK, LIN_LINK]
    ui.rows.none? { |row| row[1].include?("left in the lock") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a target is fetched for the platforms the pin's own group is consumed at, not another group's: the exporter's platform along a cross edge (dev#878)" do
    Given "an SML pin in the app group, a Linux install whose ask consumes app at linux64 and another group at win64"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    lin_path, lin_hash = build_fixture(dir, "lin.zip", "linux-mod-bytes")
    dep = build_dependency(
      "SML-win64" => { "hash" => win_hash },
      "SML-server-linux64" => { "hash" => lin_hash },
    )
    ui = RecordingUi.new
    demand = Dev::Deps::Demand.new(groups: { app: [PLATFORM::Linux64], sdk_win: [PLATFORM::Win64] })
    integration = build_integration(
      dir, ui: ui, fixtures: { WIN_LINK => win_path, LIN_LINK => lin_path },
      target_selection: SELECTION.for(executes: PLATFORM::Linux64, demand:),
    )

    When "installing"
    integration.install_all([dep])

    Then "the client zip stays in the lock: win64 is another group's platform; the note names what app is fetched for"
    integration.downloads == [LIN_LINK]
    ui.rows.first == [
      :note,
      "{{i}} SML@3.12.0: SML-win64 left in the lock — " \
        "this install fetches targets for linux64; `dev up --target <t>` for a target that builds for another",
      0,
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a lock in the retired platforms shape is selected the same way, through the integration's table (dev#839)" do
    Given "an SML pin keyed by SMR's names, installing on a Mac asked for nothing"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    lin_path, lin_hash = build_fixture(dir, "lin.zip", "linux-mod-bytes")
    dep = build_retired_dependency(
      "Windows" => { "hash" => win_hash, "link" => WIN_LINK },
      "LinuxServer" => { "hash" => lin_hash, "link" => LIN_LINK },
    )
    ui = RecordingUi.new
    integration = build_integration(
      dir, ui: ui, fixtures: { WIN_LINK => win_path, LIN_LINK => lin_path },
      target_selection: SELECTION.new(platforms: [PLATFORM::Macos]),
    )

    When "installing"
    integration.install_all([dep])

    Then "nothing downloads; the note names the targets in dev's grammar"
    integration.downloads == []
    ui.rows.last == [
      :note,
      "{{i}} SML@3.12.0: SML-win64, SML-server-linux64 left in the lock — " \
        "this install fetches targets for macos; `dev up --target <t>` for a target that builds for another",
      0,
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the install speaks through the Ui (dev#573): a cached target is a fact, a missing one a step (curl owns the terminal), each named in dev's grammar" do
    Given "an SML dep for two targets, the client zip already cached, over a recording Ui"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    lin_path, lin_hash = build_fixture(dir, "lin.zip", "linux-mod-bytes")
    dep = build_dependency(
      "SML-win64" => { "hash" => win_hash },
      "SML-server-linux64" => { "hash" => lin_hash },
    )
    store = Dev::Deps::LocalStore.new(data_root: dir)
    File.open(win_path, "rb") { |f| store.put_blob(cache_key(Dev::Deps::FicsitTarget::Windows, win_hash), f) }
    ui = RecordingUi.new
    integration = build_integration(dir, fixtures: { LIN_LINK => lin_path }, ui: ui)

    When "installing"
    integration.install_all([dep])

    Then
    ui.rows == [
      [:note, "{{v}} SML@3.12.0 (SML-win64) is cached", 0],
      [:step, "Downloading SML@3.12.0 (SML-server-linux64)", 0],
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a lock written before dev#837 still installs: its platforms block is read by SMR's names, with a note naming dev deps update" do
    Given "an SML pin keyed by SMR's target names, over a recording Ui"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    lin_path, lin_hash = build_fixture(dir, "lin.zip", "linux-mod-bytes")
    dep = build_retired_dependency(
      "Windows" => { "hash" => win_hash, "link" => WIN_LINK },
      "LinuxServer" => { "hash" => lin_hash, "link" => LIN_LINK },
    )
    ui = RecordingUi.new
    integration = build_integration(dir, fixtures: { WIN_LINK => win_path, LIN_LINK => lin_path }, ui: ui)

    When "installing"
    integration.install_all([dep])

    Then "both zips land under the same keys a relock would use; the deprecation goes through the Ui, once per pin, naming the new keys"
    store = Dev::Deps::LocalStore.new(data_root: dir)
    !store.blob(cache_key(Dev::Deps::FicsitTarget::Windows, win_hash)).nil?
    !store.blob(cache_key(Dev::Deps::FicsitTarget::LinuxServer, lin_hash)).nil?
    ui.rows.first == [
      :note,
      "deprecated: SML's pin locks its targets under `platforms:`, keyed by ficsit.app's names — " \
        "run dev deps update to relock them under `targets:` as SML-win64, SML-server-linux64",
      0,
    ]
    ui.rows.count { |row| row[1].start_with?("deprecated:") } == 1

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a pin in the targets shape gets no deprecation note" do
    Given "an SML pin keyed in dev's grammar, its zip cached"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    dep = build_dependency("SML-win64" => { "hash" => win_hash })
    store = Dev::Deps::LocalStore.new(data_root: dir)
    File.open(win_path, "rb") { |f| store.put_blob(cache_key(Dev::Deps::FicsitTarget::Windows, win_hash), f) }
    ui = RecordingUi.new
    integration = build_integration(dir, fixtures: {}, ui: ui)

    When "installing"
    integration.install_all([dep])

    Then
    ui.rows.none? { |row| row[1].start_with?("deprecated:") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a cached target costs no request: the content-cache check comes before ficsit.app is asked (dev#835)" do
    Given "a cache already holding the client zip, and a forge that would refuse any question"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    dep = build_dependency("SML-win64" => { "hash" => win_hash })
    store = Dev::Deps::LocalStore.new(data_root: dir)
    File.open(win_path, "rb") { |f| store.put_blob(cache_key(Dev::Deps::FicsitTarget::Windows, win_hash), f) }
    client = FakeFicsitClient.new({})
    integration = build_integration(dir, fixtures: {}, client:)

    When "installing again"
    integration.install_all([dep])

    Then "no download, no network"
    integration.downloads == []
    client.calls.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all raises IntegrityError and caches nothing on a hash mismatch" do
    Given "a locked hash that does not match the downloaded bytes"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    win_path, = build_fixture(dir, "win.zip", "windows-mod-bytes")
    bad_hash = "SHA256=#{"0" * 64}"
    dep = build_dependency("SML-win64" => { "hash" => bad_hash })
    integration = build_integration(dir, fixtures: { WIN_LINK => win_path })

    When "installing tampered bytes"
    error = assert_raises(Dev::Deps::FicsitIntegration::IntegrityError) do
      integration.install_all([dep])
    end

    Then "the error names the target as dev does"
    error.message.include?("SML@3.12.0 (SML-win64)")
    Dev::Deps::LocalStore.new(data_root: dir).blob(cache_key(Dev::Deps::FicsitTarget::Windows, bad_hash)).nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a version ficsit.app no longer publishes surfaces as the forge's refusal, before any download" do
    Given "a pin for a version SMR has taken down"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    _win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    dep = build_dependency("SML-win64" => { "hash" => win_hash })
    client = FakeFicsitClient.new({ "GetVersionDownload" => { "getMod" => { "version" => nil } } })
    integration = build_integration(dir, fixtures: {}, client:)

    When "installing"
    integration.install_all([dep])

    Then
    raises Dev::Deps::FicsitRepository::VersionNotPublishedError
    integration.downloads == []

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all raises MissingModIdError when the pin carries no mod id to ask ficsit.app by" do
    Given "a ficsit pin with a target to fetch and no mod_id"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    _win_path, win_hash = build_fixture(dir, "win.zip", "windows-mod-bytes")
    dep = Dev::Deps::Dependency.new(
      name: "SML", integration: :ficsit, group: :app,
      version: "3.12.0", hash: nil, metadata: { "targets" => { "SML-win64" => { "hash" => win_hash } } },
    )
    integration = build_integration(dir, fixtures: {})

    When "installing"
    integration.install_all([dep])

    Then
    e = raises Dev::Deps::FicsitIntegration::MissingModIdError
    e.message == "SML@3.12.0 carries no mod_id — run dev deps update"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "install_all raises MissingTargetsError when the dep locks no target" do
    Given "a ficsit dep resolved without a targets block"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    dep = Dev::Deps::Dependency.new(
      name: "SML", integration: :ficsit, group: :app,
      version: "3.12.0", hash: "SHA256=abc", metadata: { "target" => "Windows" },
    )
    integration = build_integration(dir, fixtures: {})

    When "installing"
    integration.install_all([dep])

    Then
    raises Dev::Deps::FicsitIntegration::MissingTargetsError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a targets key that is not the mod's is refused — the lock was written for another pin" do
    Given "an SML pin whose block carries another mod's target"
    dir = Dir.mktmpdir("dev-ficsit-int-test-")
    dep = build_dependency("Snappy-win64" => { "hash" => "SHA256=#{"a" * 64}" })
    integration = build_integration(dir, fixtures: {})

    When "installing"
    integration.install_all([dep])

    Then
    raises Dev::Deps::DependencyTarget::NotOfDependencyError

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "cache_key strips the SHA256 prefix and embeds name, version and SMR's target name" do
    When "building a cache key"
    key = cache_key(Dev::Deps::FicsitTarget::LinuxServer, "SHA256=deadbeef")

    Then
    key == "ficsit/SML-3.12.0-LinuxServer-deadbeef.zip"
  end
end
