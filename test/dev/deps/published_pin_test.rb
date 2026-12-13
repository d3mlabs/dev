# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/edge"
require "dev/deps/package_address"
require "dev/deps/package_version"
require "dev/deps/published_pin"
require "dev/deps/repo_slug"
require "dev/deps/requirement"
require "dev/deps/tap_name"

# The pin as it crosses a release boundary: what an upstream's archive
# exports and a consumer's gh row reads back as an edge.
transform!(RSpock::AST::Transformation)
class Dev::Deps::PublishedPinTest < Minitest::Test
  JQ = Dev::Deps::PackageAddress.new(integration: :brew, name: "jq", coordinate: Dev::Deps::TapName.new(name: "homebrew/core"))
  CURSOR_CLI = Dev::Deps::PackageAddress.new(integration: :cask, name: "cursor-cli")

  CARRIED = Dev::Deps::PublishedPin.new(
    address: JQ, version: "1.7.1", targets: [],
    source: "homebrew/core@abc123", digest: nil, metadata: { "tap" => "homebrew/core", "tap_commit" => "abc123" },
  )
  COORDINATE = Dev::Deps::PublishedPin.new(address: JQ, version: "1.7.1", targets: [])
  CASK = Dev::Deps::PublishedPin.new(address: CURSOR_CLI, version: nil, targets: [], metadata: { "cask" => true })

  test "a carried pin reads back as an edge asking exactly its version, minted from what it carries — no universe asked" do
    When
    edge = CARRIED.edge

    Then
    edge == Dev::Deps::Edge.new(
      declaration: Dev::Deps::Declaration.new(
        name: "jq", integration: :brew, requirement: Dev::Deps::Requirement::Exact.new(version: "1.7.1"),
        coordinate: Dev::Deps::TapName.new(name: "homebrew/core"),
      ),
      carried: Dev::Deps::PackageVersion.carried(
        version: "1.7.1", digest: nil, source: "homebrew/core@abc123", metadata: { "tap" => "homebrew/core", "tap_commit" => "abc123" },
      ),
    )
  end

  test "a coordinate pin — written before exports carried the pin — asks exactly its version of the universe, carrying nothing" do
    Expect
    !COORDINATE.carried?
    COORDINATE.edge.declaration.requirement == Dev::Deps::Requirement::Exact.new(version: "1.7.1")
    COORDINATE.edge.carried.nil?
  end

  test "a versionless pin (a cask) asks any of its universe and carries nothing: its name is the whole coordinate" do
    Expect
    CASK.edge.declaration == Dev::Deps::Declaration.new(name: "cursor-cli", integration: :cask, requirement: Dev::Deps::Requirement::Any.new)
    CASK.edge.carried.nil?
  end

  test "the wire form round-trips each regime, writing only what the pin has — #{what}" do
    Expect
    pin.to_json_hash == json
    Dev::Deps::PublishedPin.from_json_hash(json) == pin

    Where
    what         | pin        | json
    "carried"    | CARRIED    | { "integration" => "brew", "name" => "jq", "coordinate" => { "tap" => "homebrew/core" }, "version" => "1.7.1", "targets" => [], "source" => "homebrew/core@abc123", "metadata" => { "tap" => "homebrew/core", "tap_commit" => "abc123" } }
    "coordinate" | COORDINATE | { "integration" => "brew", "name" => "jq", "coordinate" => { "tap" => "homebrew/core" }, "version" => "1.7.1", "targets" => [] }
    "cask"       | CASK       | { "integration" => "cask", "name" => "cursor-cli", "targets" => [], "metadata" => { "cask" => true } }
  end

  test "a malformed entry is refused — #{what}" do
    When
    Dev::Deps::PublishedPin.from_json_hash(json)

    Then
    error = raises(StandardError)
    error.message.include?(said)

    Where
    what                     | json                                                                                | said
    "no version, not a cask" | { "integration" => "gh", "name" => "ai-flow", "targets" => [] }                     | "version"
    "targets not a list"     | { "integration" => "gh", "name" => "ai-flow", "version" => "v1", "targets" => "x" } | "targets: expected a list"
    "metadata not an object" | { "integration" => "gh", "name" => "ai-flow", "version" => "v1", "targets" => [], "metadata" => 1 } | "metadata: expected an object"
  end
end
