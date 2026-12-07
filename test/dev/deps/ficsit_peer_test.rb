# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/coordinate"
require "dev/deps/ficsit_peer"
require "dev/deps/package_address"
require "dev/deps/requirement"
require "dev/lifecycle/manifest"

transform!(RSpock::AST::Transformation)
class Dev::Deps::FicsitPeerTest < Minitest::Test
  EXPORT = Dev::Lifecycle::Manifest::Release::Export
  ADDRESS = Dev::Deps::PackageAddress
  CARET = Dev::Deps::Requirement::Caret

  def ficsit(name, version, targets: [])
    EXPORT.new(address: ADDRESS.new(integration: :ficsit, name:), version:, targets:)
  end

  test "an exported ficsit pin is a peer: the mod by its reference, required at the caret range over the version locked" do
    When
    peer = Dev::Deps::FicsitPeer.of_export(ficsit("SML", "3.11.1", targets: ["SML-win64", "SML-server-linux64"]))

    Then "the targets the pin locks are no part of it: SMR installs the peer's own target beside the mod"
    peer == Dev::Deps::FicsitPeer.new(mod_reference: "SML", requirement: CARET.new(version: "3.11.1"))
    peer.requirement.to_s == "^3.11.1"
    peer.to_s == "SML ^3.11.1"
  end

  test "a version SMR would not have published is refused by the requirement" do
    When
    Dev::Deps::FicsitPeer.of_export(ficsit("SML", "latest"))

    Then
    raises Dev::Deps::Requirement::ParseError
  end

  test "of_exports keeps the ficsit pins, each once, in export order — the other integrations are not SMR's to install" do
    Given "two shipments' exports concatenated: the same lock twice, plus a gh source tree and a steam depot"
    exports = [
      EXPORT.new(address: ADDRESS.new(integration: :gh, name: "SML", coordinate: Dev::Deps::RepoSlug.new(slug: "satisfactorymodding/SatisfactoryModLoader")),
        version: "v3.11.1", targets: []),
      ficsit("SML", "3.11.1", targets: ["SML-win64"]),
      ficsit("AreaActions", "2.5.0", targets: ["AreaActions-win64"]),
      EXPORT.new(address: ADDRESS.new(integration: :steam, name: "SatisfactoryServer"), version: "20250101", targets: ["SatisfactoryServer-linux64"]),
      ficsit("SML", "3.11.1", targets: ["SML-win64"]),
      ficsit("AreaActions", "2.5.0", targets: ["AreaActions-win64"]),
    ]

    Expect
    Dev::Deps::FicsitPeer.of_exports(exports) == [
      Dev::Deps::FicsitPeer.new(mod_reference: "SML", requirement: CARET.new(version: "3.11.1")),
      Dev::Deps::FicsitPeer.new(mod_reference: "AreaActions", requirement: CARET.new(version: "2.5.0")),
    ]
    Dev::Deps::FicsitPeer.of_exports([]) == []
  end

  test "one mod exported at two versions is refused: the shipments were not packaged under one lock" do
    When
    Dev::Deps::FicsitPeer.of_exports([ficsit("SML", "3.11.1"), ficsit("AreaActions", "2.5.0"), ficsit("SML", "3.12.0")])

    Then
    e = raises Dev::Deps::FicsitPeer::ConflictingVersionsError
    e.message == "SML is exported at 3.11.1 and 3.12.0 — the shipments were not packaged under one lock; `dev package` them again from this checkout"
  end

  test "peers are values" do
    Given
    a = Dev::Deps::FicsitPeer.new(mod_reference: "SML", requirement: CARET.new(version: "3.11.1"))
    b = Dev::Deps::FicsitPeer.new(mod_reference: "SML", requirement: CARET.new(version: "3.11.1"))

    Expect
    a == b
    a.hash == b.hash
    a != Dev::Deps::FicsitPeer.new(mod_reference: "SML", requirement: CARET.new(version: "3.12.0"))
    a != Dev::Deps::FicsitPeer.new(mod_reference: "AreaActions", requirement: CARET.new(version: "3.11.1"))
  end
end
