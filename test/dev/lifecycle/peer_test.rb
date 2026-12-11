# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "pathname"
require "support/value_semantics_assertions"

# The values a placement speaks in: a peer (an export at a target, a path
# and a hash) and the two bare destinations.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::PeerTest < Minitest::Test
  include ValueSemanticsAssertions

  EXPORT = Dev::Lifecycle::Manifest::Release::Export
  ADDRESS = Dev::Deps::PackageAddress
  TARGET = Dev::Deps::DependencyTarget
  PLATFORM = Dev::Lifecycle::Platform
  DESTINATION = Dev::Lifecycle::PeerDestination

  SML = EXPORT.new(address: ADDRESS.new(integration: :ficsit, name: "SML"), version: "3.11.1", targets: ["SML-server-linux64"])

  def peer(target: TARGET.parse("SML-server-linux64", dependency: "SML"), path: Pathname("FactoryGame/Mods/SML"), integrity: "SHA256=bb")
    Dev::Lifecycle::Peer.new(export: SML, target:, path:, integrity:)
  end

  test "a peer is its export, target, path and hash; it is named after its pin and reads as its target at its version" do
    Expect
    peer.name == "SML"
    peer.to_s == "SML-server-linux64 3.11.1"
    assert_value_semantics peer, equal_to: peer, unequal_to: [
      peer(target: TARGET.parse("SML-win64", dependency: "SML")),
      peer(path: Pathname("Mods/SML")),
      peer(integrity: "SHA256=aa"),
    ]
  end

  test "a runtime destination is its root and platform; a stage its root and archive; the two never compare equal" do
    Given
    runtime = DESTINATION::Runtime.new(root: Pathname("/depot/install"), platform: PLATFORM::Linux64)
    stage = DESTINATION::Stage.new(root: Pathname("/scratch/peers/snappy"), archive: Pathname("/store/snappy.zip"))

    Expect
    runtime.root == Pathname("/depot/install")
    stage.root == Pathname("/scratch/peers/snappy")
    assert_value_semantics runtime,
      equal_to: DESTINATION::Runtime.new(root: Pathname("/depot/install"), platform: PLATFORM::Linux64),
      unequal_to: [
        DESTINATION::Runtime.new(root: Pathname("/depot/install"), platform: PLATFORM::Win64),
        DESTINATION::Runtime.new(root: Pathname("/other"), platform: PLATFORM::Linux64),
        stage,
      ]
    assert_value_semantics stage,
      equal_to: DESTINATION::Stage.new(root: Pathname("/scratch/peers/snappy"), archive: Pathname("/store/snappy.zip")),
      unequal_to: [DESTINATION::Stage.new(root: Pathname("/scratch/peers/snappy"), archive: Pathname("/store/other.zip"))]
  end
end
