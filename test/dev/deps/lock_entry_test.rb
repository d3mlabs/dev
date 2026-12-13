# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/lock_entry"
require "dev/deps/published_pin"

# One pin's entry in deps.lock: the spelling, written and read, in one place.
transform!(RSpock::AST::Transformation)
class Dev::Deps::LockEntryTest < Minitest::Test
  ENTRY = Dev::Deps::LockEntry.new
  PLACEMENT = Dev::Deps::Placement
  DARWIN = Dev::Deps::Environment::Host.new(os: :darwin)
  LINUX = Dev::Deps::Environment::Host.new(os: :linux)
  IMAGE = Dev::Deps::Environment::Image.new(name: "app-linux")
  BY_XCODE = Dev::Deps::Admission::ByNeed.new(integration: :xcode)
  BY_AI_FLOW = Dev::Deps::Admission::ByEdge.new(admitter: Dev::Deps::PackageId.new(integration: :gh, name: "ai-flow"))

  class << self
    # Class-level so a Where table can call it.
    def pin(name: "xcodes", integration: :brew, version: "1.6.2", hash: nil, source: nil, metadata: {}, placement: PLACEMENT.new(group: :build), admissions: [])
      Dev::Deps::Dependency.new(name:, integration:, version:, hash:, source:, metadata:, placement:, admissions:)
    end
  end

  def pin(**)
    self.class.pin(**)
  end

  test "an entry is the pin's slots, then the integration's facts, then its placement, then its admissions — the order every lock on disk has" do
    Given "a pin with every line"
    held = pin(
      hash: "SHA256=abc", source: "xcodesorg/made@def456",
      metadata: { "tap" => "xcodesorg/made", "tap_commit" => "def456" },
      placement: PLACEMENT.new(group: :editor, environments: Set[IMAGE, LINUX, DARWIN], env: "ci"),
      admissions: [BY_XCODE, BY_AI_FLOW],
    )

    When
    written = ENTRY.write(held)

    Then "the keys in lock order; the environments and admitters sorted"
    written.keys == %w[group version hash source tap tap_commit env environments needed_by admitted_by]
    written.fetch("group") == "editor"
    written.fetch("environments") == { "host" => %w[darwin linux], "image" => ["app-linux"] }
    written.fetch("env") == "ci"
    written.fetch("needed_by") == ["xcode"]
    written.fetch("admitted_by") == ["gh:ai-flow"]
    ENTRY.read(name: "xcodes", integration: :brew, attrs: written) == held
  end

  test "a line a pin does not have is not written — #{what}" do
    Expect
    ENTRY.write(a_pin).keys == keys
    ENTRY.read(name: a_pin.name, integration: a_pin.integration, attrs: ENTRY.write(a_pin)) == a_pin

    Where
    what                 | a_pin                                                                             | keys
    "a universal pin"    | pin                                                                               | %w[group version]
    "held on a host"     | pin(placement: PLACEMENT.new(group: :build, environments: Set[DARWIN]))           | %w[group version environments]
    "an env"             | pin(placement: PLACEMENT.new(group: :build, env: "ci"))                           | %w[group version env]
    "a versionless cask" | pin(integration: :cask, version: nil, metadata: { "cask" => true })               | %w[group cask]
    "a need"             | pin(admissions: [BY_XCODE])                                                       | %w[group version needed_by]
    "an edge"            | pin(admissions: [BY_AI_FLOW])                                                     | %w[group version admitted_by]
  end

  test "reading takes the slots, the placement and the admissions out of the entry; what is left is the integration's facts" do
    When
    read = ENTRY.read(name: "xcodes", integration: :brew, attrs: {
      "group" => "build", "version" => "1.6.2", "tap" => "xcodesorg/made",
      "env" => "ci", "environments" => { "host" => ["darwin"] }, "needed_by" => ["xcode"], "admitted_by" => ["gh:ai-flow"],
    })

    Then
    read.metadata == { "tap" => "xcodesorg/made" }
    read.placement == PLACEMENT.new(group: :build, environments: Set[DARWIN], env: "ci")
    read.admissions == [BY_XCODE, BY_AI_FLOW]
    read.version == "1.6.2"
  end

  test "an entry's lines beyond its slots are what a carried pin crosses a release with, and reading a published pin back under a group is the pin the lock held" do
    Given "a pin held on darwin, needed by xcode"
    held = pin(
      source: "xcodesorg/made@def456", metadata: { "tap" => "xcodesorg/made" },
      placement: PLACEMENT.new(group: :xcode, environments: Set[DARWIN]), admissions: [BY_XCODE],
    )

    When "it crosses as a published pin carrying those lines"
    lines = ENTRY.lines(held)
    published = Dev::Deps::PublishedPin.new(
      address: Dev::Deps::PackageAddress.new(integration: :brew, name: "xcodes", coordinate: Dev::Deps::TapName.new(name: "xcodesorg/made")),
      version: "1.6.2", targets: [], source: "xcodesorg/made@def456", digest: nil, metadata: lines,
    )

    Then
    lines == { "tap" => "xcodesorg/made", "environments" => { "host" => ["darwin"] }, "needed_by" => ["xcode"] }
    ENTRY.carried(group: :xcode, pin: published) == held
  end

  test "the environments an entry's lines hold a pin in: none for a universal pin, the set for a held one" do
    Expect
    ENTRY.environments({}).nil?
    ENTRY.environments("tap" => "homebrew/core").nil?
    ENTRY.environments("environments" => { "image" => ["app-linux"], "host" => ["linux", "darwin"] }) == Set[IMAGE, LINUX, DARWIN]
  end

  test "an admitted_by line that is not <integration>:<name> is refused" do
    When
    ENTRY.read(name: "jq", integration: :brew, attrs: { "group" => "build", "version" => "1.7", "admitted_by" => ["ai-flow"] })

    Then
    raises Dev::Deps::PackageId::MalformedIdError
  end
end
