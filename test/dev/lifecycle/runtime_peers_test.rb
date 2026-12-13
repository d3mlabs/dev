# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/registry"
require "dev/deps/lockfile_store"
require "dev/deps/repository"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "tmpdir"

# What `run` places before the launch, over a real deps.lock in a temp
# project: the target's exported pins into the one runtime its closure
# pins that executes here, through a layout; nothing when the target
# exports nothing or its closure pins no such runtime; a refusal when it
# pins several.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::RuntimePeersTest < Minitest::Test
  DECLARATION = Dev::Lifecycle::TargetDeclaration
  BUILDER = Dev::Lifecycle::BuilderSpec::Script.new(command: "./bin/build")
  PLATFORM = Dev::Lifecycle::Platform

  # A mod in `runtime`, exported by the plugin; the Linux server depot in
  # `integration`, which the server target installs; a Windows depot in
  # `windows`, a second one in `spare`.
  LOCK = <<~YAML
    ficsit:
      SML:
        group: runtime
        version: 3.11.1
        targets:
          SML-server-linux64:
            hash: SHA256=bb
    steam:
      SatisfactoryServer:
        group: integration
        version: "15321746"
        app: "1690800"
        targets:
          SatisfactoryServer-linux64: {}
      SatisfactoryServerWindows:
        group: windows
        version: "15321746"
        app: "1690800"
        targets:
          SatisfactoryServerWindows-win64: {}
      SpareServer:
        group: spare
        version: "1"
        app: "1690800"
        targets:
          SpareServer-linux64: {}
  YAML

  # A runtime whose root is `<data>/<pin name>`, executing the platform
  # the pin's one target names.
  class FakeRuntime
    include Dev::Lifecycle::Runtime

    def initialize(data)
      @data = data
    end

    def root_of(pin)
      @data / pin.name
    end

    def platform_of(pin)
      Dev::Deps::DependencyTarget.parse(pin.metadata.fetch("targets").keys.first, dependency: pin.name).platform
    end
  end

  # A layout placing each pin at `Mods/<name>`.
  class FakeLayout
    include Dev::Lifecycle::PeerLayout

    def peer_of(export, destination)
      Dev::Lifecycle::Peer.new(
        export:, target: Dev::Deps::DependencyTarget.new(dependency: export.address.name, role: "server", platform: destination.platform),
        path: Pathname("Mods") / export.address.name, integrity: "SHA256=bb",
      )
    end

    def materialize(peer, into:)
      (into / "placed").write(peer.to_s)
    end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("runtime-peers-"))
    (@root / "deps.lock").write(LOCK)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # The plugin exports `runtime`; the server runs it in the depot, and
  # exports what it exports; a windows server runs the Windows depot; a
  # doubled server installs two Linux depots; a bare target runs nothing.
  def declarations
    [
      DECLARATION.new(name: "snappy", builder: BUILDER, exports: [:runtime]),
      DECLARATION.new(name: "snappy-server", builder: BUILDER, depends_on: ["snappy"], deps: [:integration]),
      DECLARATION.new(name: "snappy-windows", builder: BUILDER, depends_on: ["snappy"], deps: [:windows]),
      DECLARATION.new(name: "snappy-doubled", builder: BUILDER, depends_on: ["snappy"], deps: [:integration, :spare]),
      DECLARATION.new(name: "bare", builder: BUILDER, deps: [:integration]),
    ]
  end

  def target(name)
    Dev::Lifecycle::Target.parse(name, declarations)
  end

  def lock_store
    Dev::Deps::LockfileStore.new(dir: @root)
  end

  def closure
    Dev::Lifecycle::Closure.new(declarations:, lock_groups: lock_store.read.integrations_by_group, kinds: Dev::Deps::Registry.kinds)
  end

  def peers(closure: self.closure, executes: PLATFORM::Linux64)
    Dev::Lifecycle::RuntimePeers.new(
      closure:,
      lock_store:,
      runtimes: { steam: FakeRuntime.new(@root / "data") },
      exports: Dev::Lifecycle::ExportedPins.new(closure:, lock_store:, repositories: { ficsit: Dev::Deps::Repository.new, steam: Dev::Deps::Repository.new }, kinds: Dev::Deps::Registry.kinds, entries: Dev::Deps::LockEntry.new),
      placement: Dev::Lifecycle::PeerPlacement.new(layouts: { ficsit: FakeLayout.new }),
      executes:,
    )
  end

  test "the target's exported peers are placed into the runtime its closure pins for the platform this host executes" do
    When
    placed = peers.place(target("snappy-server"))

    Then "SML went into the Linux depot's root, for linux64; the depot itself, exported too, is no peer the layout knows"
    placed.map { |peer| [peer.peer.target.name, peer.dir] } == [["SML-server-linux64", @root / "data" / "SatisfactoryServer" / "Mods" / "SML"]]
    (@root / "data" / "SatisfactoryServer" / "Mods" / "SML" / "placed").read == "SML-server-linux64 3.11.1"
  end

  test "a target exporting nothing places nothing, whatever its closure pins" do
    Expect
    peers.place(target("bare")) == []
  end

  test "a closure pinning no runtime this host executes places nothing: the Windows depot is not what a linux64 host launches" do
    Expect
    peers.place(target("snappy-windows")) == []
    peers.place(target("snappy")) == []
  end

  test "a closure pinning two runtimes this host executes is refused naming them: one launch loads one runtime" do
    When
    peers.place(target("snappy-doubled"))

    Then
    e = raises Dev::Lifecycle::RuntimePeers::SeveralRuntimesError
    e.message == "snappy-doubled is run against 2 runtimes this host executes: SatisfactoryServer@15321746, SpareServer@1 — " \
      "one launch loads one runtime; narrow the target's `deps:` to the group holding the one it runs in"
  end

  test "asked while the graph is unbound, the ask is refused naming the remediation" do
    When
    peers(closure: nil).place(target("snappy-server"))

    Then
    e = raises Dev::Lifecycle::RuntimePeers::UnresolvedGraphError
    e.message == "the targets' dependency graph is unbound: the lock could not be read against dev.yml — run `dev deps update`"
  end
end
