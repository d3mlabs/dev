# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/demand"
require "dev/deps/dependency"
require "dev/deps/package_id"
require "dev/lifecycle/platform"
require "support/value_semantics_assertions"

transform!(RSpock::AST::Transformation)
class Dev::Deps::DemandTest < Minitest::Test
  include ValueSemanticsAssertions

  DEMAND = Dev::Deps::Demand
  ID = Dev::Deps::PackageId
  PLATFORM = Dev::Lifecycle::Platform

  def dep(name, group:, integration: :brew)
    Dev::Deps::Dependency.new(name: name, integration: integration, group: group, version: "1", hash: nil, metadata: {})
  end

  test "covers a pin of a demanded group, or one demanded by identity whatever its group; NONE covers nothing" do
    Given
    demand = DEMAND.new(groups: [:shell], pins: [ID.new(integration: :image, name: "snappy-linux")])

    Expect
    demand.covers?(dep("shellcheck", group: :shell))
    demand.covers?(dep("snappy-linux", group: :project, integration: :image))
    !demand.covers?(dep("snappy-linux", group: :project, integration: :brew))
    !demand.covers?(dep("rake", group: :project))
    !demand.empty?
    DEMAND::NONE.empty?
    !DEMAND::NONE.covers?(dep("rake", group: :project))
  end

  test "an image pin is covered by identity only — never through its group: the image a target runs in is its placement (dev#823)" do
    Given "a demand over the root group, where the lock pins the image, with no image placed"
    demand = DEMAND.new(groups: [:project, :style])

    Expect
    demand.covers?(dep("python@3.12", group: :project, integration: :python))
    !demand.covers?(dep("snappy-linux", group: :project, integration: :image))
    DEMAND.new(groups: [:project], pins: [ID.new(integration: :image, name: "snappy-linux")]).covers?(dep("snappy-linux", group: :project, integration: :image))
  end

  test "the union keeps each group, pin and platform once, in first-seen order" do
    Given
    image = ID.new(integration: :image, name: "snappy-linux")
    tests = DEMAND.new(groups: [:test, :build, :project], pins: [image], platforms: [PLATFORM::Linux64])
    format = DEMAND.new(groups: [:style, :project], pins: [image])
    client = DEMAND.new(groups: [:project], platforms: [PLATFORM::Win64, PLATFORM::Linux64])

    Expect
    (tests | format) == DEMAND.new(groups: [:test, :build, :project, :style], pins: [image], platforms: [PLATFORM::Linux64])
    (tests | client) == DEMAND.new(groups: [:test, :build, :project], pins: [image], platforms: [PLATFORM::Linux64, PLATFORM::Win64])
    (DEMAND::NONE | format) == format
  end

  test "the platforms are what the demanding targets build for — carried for the install's target selection, covering no pin by themselves (dev#839)" do
    Given
    demand = DEMAND.new(platforms: [PLATFORM::Linux64])

    Expect
    demand.platforms == [PLATFORM::Linux64]
    !demand.empty?
    !demand.covers?(dep("SML", group: :project, integration: :ficsit))
  end

  test "value semantics: equal by groups, pins and platforms" do
    Expect
    assert_value_semantics(
      DEMAND.new(groups: [:shell], pins: [ID.new(integration: :image, name: "a")], platforms: [PLATFORM::Linux64]),
      equal_to: DEMAND.new(groups: [:shell], pins: [ID.new(integration: :image, name: "a")], platforms: [PLATFORM::Linux64]),
      unequal_to: [
        DEMAND.new(groups: [:shell]),
        DEMAND.new(groups: [:shell], pins: [ID.new(integration: :image, name: "a")]),
        DEMAND::NONE,
      ],
    )
  end
end
