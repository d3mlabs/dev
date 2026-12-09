# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/ficsit_integration"
require "dev/deps/ficsit_peer_layout"
require "dev/deps/ficsit_target"
require "dev/deps/local_store"
require "dev/deps/package_address"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "support/alpakit_fixtures"
require "tmpdir"

# Where a ficsit mod lives and which target a destination takes, over a
# real deps.lock, a real content cache and real Alpakit zips in a temp
# directory: the runtime takes the pin's one target for its platform,
# the stage the target its own archive was cooked for; the zip `dev up`
# cached is what lands under `FactoryGame/Mods/<ModReference>/`.
transform!(RSpock::AST::Transformation)
class Dev::Deps::FicsitPeerLayoutTest < Minitest::Test
  include AlpakitFixtures

  EXPORT = Dev::Lifecycle::Manifest::Release::Export
  ADDRESS = Dev::Deps::PackageAddress
  PLATFORM = Dev::Lifecycle::Platform
  DESTINATION = Dev::Lifecycle::PeerDestination
  FICSIT = Dev::Deps::FicsitTarget

  WIN_HASH = "SHA256=#{"a" * 64}".freeze
  WIN_SERVER_HASH = "SHA256=#{"c" * 64}".freeze
  LIN_HASH = "SHA256=#{"b" * 64}".freeze

  LOCK = <<~YAML
    ficsit:
      SML:
        group: runtime
        version: 3.11.1
        mod_id: 9VPGa7Pi6sEfLk
        targets:
          SML-win64:
            hash: #{WIN_HASH}
          SML-server-linux64:
            hash: #{LIN_HASH}
      Both:
        group: runtime
        version: 1.0.0
        targets:
          Both-win64:
            hash: #{WIN_HASH}
          Both-server-win64:
            hash: #{WIN_SERVER_HASH}
      Unhashed:
        group: runtime
        version: 1.0.0
        targets:
          Unhashed-server-linux64: {}
  YAML
    .freeze

  def setup
    @root = Pathname(Dir.mktmpdir("ficsit-peer-layout-"))
    @project = @root / "project"
    @project.mkpath
    (@project / "deps.lock").write(LOCK)
    @store = Dev::Deps::LocalStore.new(data_root: (@root / "data").to_s)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def layout
    Dev::Deps::FicsitPeerLayout.new(project_root: @project, store: @store)
  end

  def export(name = "SML", version: "3.11.1")
    EXPORT.new(address: ADDRESS.new(integration: :ficsit, name:), version:, targets: [])
  end

  def runtime(platform = PLATFORM::Linux64)
    DESTINATION::Runtime.new(root: @root / "install", platform:)
  end

  # A stage beside snappy's own archive, cooked for +target+.
  def stage(target = "LinuxServer")
    DESTINATION::Stage.new(root: @root / "peers", archive: alpakit_zip(@root, "snappy-#{target}", mod_reference: "Snappy", target:))
  end

  # SML's LinuxServer zip, as `dev up` cached it.
  def cache_sml
    zip = alpakit_zip(@root, "SML-LinuxServer", mod_reference: "SML", target: "LinuxServer", binaries: { "Binaries/Linux/libSML.so" => "elf" })
    key = Dev::Deps::FicsitIntegration.cache_key(name: "SML", version: "3.11.1", target: FICSIT::LinuxServer, hash: LIN_HASH)
    File.open(zip, "rb") { |file| @store.put_blob(key, file) }
  end

  test "for a runtime, the peer is the pin's one target for the platform it executes, at FactoryGame/Mods/<ModReference>, hashed as the lock says" do
    When
    peer = layout.peer_of(export, runtime)

    Then
    peer.target.name == "SML-server-linux64"
    peer.path == Pathname("FactoryGame/Mods/SML")
    peer.integrity == LIN_HASH
    peer.export == export
  end

  test "for a stage, the peer is the target the stage's own archive was cooked for: #{cooked} → #{expected}" do
    Expect
    layout.peer_of(export, stage(cooked)).target.name == expected

    Where
    cooked        | expected
    "LinuxServer" | "SML-server-linux64"
    "Windows"     | "SML-win64"
  end

  test "one stage's archive is read once however many peers it has" do
    Given "a Windows stage and one layout"
    one_layout = layout
    one_stage = stage("Windows")

    When "two peers of the same stage, the archive gone between them"
    first = one_layout.peer_of(export, one_stage)
    one_stage.archive.delete
    second = one_layout.peer_of(export("Both", version: "1.0.0"), one_stage)

    Then "the second read nothing from the archive"
    first.target.name == "SML-win64"
    second.target.name == "Both-win64"
  end

  test "materialising a peer extracts the content-cached zip of its target into the mod's directory" do
    Given "the zip in the cache and the peer's directory"
    cache_sml
    peer = layout.peer_of(export, runtime)
    into = @root / "install" / peer.path
    into.mkpath

    When
    layout.materialize(peer, into:)

    Then "the plugin's tree is there, as the mod manager would leave it"
    (into / "SML.uplugin").file?
    (into / "Content" / "Paks" / "LinuxServer" / "SMLFactoryGame-LinuxServer.pak").file?
    (into / "Binaries" / "Linux" / "libSML.so").read == "elf"
  end

  test "a peer whose zip is not in the cache is refused naming the install that fetches it" do
    When
    layout.materialize(layout.peer_of(export, runtime), into: @root / "install" / "FactoryGame" / "Mods" / "SML")

    Then
    e = raises Dev::Deps::FicsitPeerLayout::NotCachedError
    e.message == "SML-server-linux64@3.11.1 is not in this host's cache — run `dev up --target <a target that builds for it>`"
  end

  test "an export this checkout's lock does not pin is refused: the shipment was built against another lock" do
    When
    layout.peer_of(export("Other", version: "1.0.0"), runtime)

    Then
    e = raises Dev::Deps::FicsitPeerLayout::UnpinnedPeerError
    e.message == "Other is exported but not pinned in this checkout's lock — the shipment was built against another lock"
  end

  test "an export at another version than the lock's is refused, naming both" do
    When
    layout.peer_of(export(version: "3.12.0"), runtime)

    Then
    e = raises Dev::Deps::FicsitPeerLayout::PeerVersionMismatchError
    e.message == "SML is exported at 3.12.0 but this checkout's lock pins 3.11.1 — the shipment was built against another lock"
  end

  test "a runtime whose platform the pin locks no target for is refused, naming what it locks" do
    When
    layout.peer_of(export, runtime(PLATFORM::Macos))

    Then
    e = raises Dev::Deps::FicsitPeerLayout::NoPeerTargetError
    e.message == "SML@3.11.1 locks no target for macos (it locks SML-win64, SML-server-linux64) — run `dev deps update`"
  end

  test "a runtime whose platform the pin locks two targets for is refused: the runtime names only its platform" do
    When
    layout.peer_of(export("Both", version: "1.0.0"), runtime(PLATFORM::Win64))

    Then
    e = raises Dev::Deps::FicsitPeerLayout::AmbiguousPeerTargetError
    e.message == "Both@1.0.0 locks Both-win64, Both-server-win64 for win64, and a runtime names only its platform — " \
      "nothing says which the runtime loads"
  end

  test "a stage whose archive was cooked for a target the pin does not lock is refused, naming both" do
    When
    layout.peer_of(export("Both", version: "1.0.0"), stage("LinuxServer"))

    Then
    e = raises Dev::Deps::FicsitPeerLayout::NoPeerTargetError
    e.message == "snappy-LinuxServer.zip is built for Both-server-linux64, which Both@1.0.0 does not lock (it locks Both-win64, Both-server-win64) — " \
      "run `dev deps update`"
  end

  test "a locked target without a hash is refused: nothing to place by" do
    When
    layout.peer_of(export("Unhashed", version: "1.0.0"), runtime)

    Then
    e = raises Dev::Deps::FicsitPeerLayout::UnhashedPeerTargetError
    e.message == "Unhashed@1.0.0 locks Unhashed-server-linux64 without a hash — run `dev deps update`"
  end
end
