# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "tmpdir"

# The protocol around a layout's answer, over a real destination root: a
# peer is placed where the layout says, idempotent on the hash the
# marker records, replaced whole when it is not current, and an export
# of an integration without a layout is not placed at all.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::PeerPlacementTest < Minitest::Test
  EXPORT = Dev::Lifecycle::Manifest::Release::Export
  ADDRESS = Dev::Deps::PackageAddress
  TARGET = Dev::Deps::DependencyTarget

  SML = EXPORT.new(address: ADDRESS.new(integration: :ficsit, name: "SML"), version: "3.11.1", targets: ["SML-server-linux64"])
  TOOL = EXPORT.new(address: ADDRESS.new(integration: :gh, name: "tool"), version: "v1", targets: [])

  # A layout of one integration: each pin lives at `Mods/<name>`, its
  # artifact a file of the hash's bytes, and it records what it was asked
  # to materialise.
  class ModsLayout
    include Dev::Lifecycle::PeerLayout

    attr_reader :materialized

    def initialize(integrity:)
      @integrity = integrity
      @materialized = []
    end

    def peer_of(export, destination)
      Dev::Lifecycle::Peer.new(
        export:, target: TARGET.new(dependency: export.address.name, role: "server", platform: destination.platform),
        path: Pathname("Mods") / export.address.name, integrity: @integrity,
      )
    end

    def materialize(peer, into:)
      @materialized << peer
      (into / "artifact").write(peer.integrity)
    end
  end

  def setup
    @root = Pathname(Dir.mktmpdir("peer-placement-"))
    @destination = Dev::Lifecycle::PeerDestination::Runtime.new(root: @root / "install", platform: Dev::Lifecycle::Platform::Linux64)
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def placement(layout)
    Dev::Lifecycle::PeerPlacement.new(layouts: { ficsit: layout })
  end

  test "a peer is materialised where the layout says and marked with its hash; an export of an integration without a layout is not placed" do
    Given
    layout = ModsLayout.new(integrity: "SHA256=bb")

    When
    placed = placement(layout).place([TOOL, SML], @destination)

    Then "one peer, refreshed, at the runtime's Mods/SML; the gh pin went nowhere"
    placed.map { |peer| [peer.peer.target.name, peer.dir, peer.refreshed] } == [["SML-server-linux64", @root / "install" / "Mods" / "SML", true]]
    (@root / "install" / "Mods" / "SML" / "artifact").read == "SHA256=bb"
    (@root / "install" / "Mods" / "SML" / Dev::Lifecycle::PeerPlacement::MARKER).read == "SHA256=bb"
    layout.materialized.map(&:name) == ["SML"]
    placed.first.to_s == "SML-server-linux64 3.11.1 → #{@root / "install" / "Mods" / "SML"}"
  end

  test "a peer whose marker records the same hash is left as it is: the second placement materialises nothing" do
    Given "a first placement"
    layout = ModsLayout.new(integrity: "SHA256=bb")
    placement(layout).place([SML], @destination)
    (@root / "install" / "Mods" / "SML" / "saves.txt").write("the server wrote this")

    When
    placed = placement(layout).place([SML], @destination)

    Then "current, untouched, and the directory kept what the runtime wrote into it"
    placed.map(&:refreshed) == [false]
    placed.first.to_s.end_with?(" (current)")
    layout.materialized.size == 1
    (@root / "install" / "Mods" / "SML" / "saves.txt").exist?
  end

  test "a peer whose directory #{case_name} is replaced whole: nothing of what was there rides along" do
    Given "a directory at the peer's path in that state"
    dir = @root / "install" / "Mods" / "SML"
    dir.mkpath
    (dir / "stale.pak").write("from before")
    (dir / Dev::Lifecycle::PeerPlacement::MARKER).write(marker) if marker

    When
    placed = placement(ModsLayout.new(integrity: "SHA256=bb")).place([SML], @destination)

    Then
    placed.map(&:refreshed) == [true]
    !(dir / "stale.pak").exist?
    (dir / "artifact").read == "SHA256=bb"
    (dir / Dev::Lifecycle::PeerPlacement::MARKER).read == "SHA256=bb"

    Where
    case_name                  | marker
    "records another hash"     | "SHA256=aa"
    "has no marker"            | nil
  end

  test "a layout's refusal bubbles out of the placement as it is" do
    Given "a layout refusing every export"
    layout = Class.new do
      include Dev::Lifecycle::PeerLayout

      def peer_of(export, _destination)
        raise ArgumentError, "#{export.address.name} is nobody's peer"
      end

      def materialize(_peer, into:); end
    end.new

    When
    placement(layout).place([SML], @destination)

    Then
    e = raises ArgumentError
    e.message == "SML is nobody's peer"
  end
end
