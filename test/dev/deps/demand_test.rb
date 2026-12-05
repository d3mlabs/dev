# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/demand"
require "dev/deps/dependency"
require "dev/deps/package_id"
require "support/value_semantics_assertions"

transform!(RSpock::AST::Transformation)
class Dev::Deps::DemandTest < Minitest::Test
  include ValueSemanticsAssertions

  DEMAND = Dev::Deps::Demand
  ID = Dev::Deps::PackageId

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

  test "the union keeps each group and pin once, in first-seen order" do
    Given
    image = ID.new(integration: :image, name: "snappy-linux")
    tests = DEMAND.new(groups: [:test, :build, :project], pins: [image])
    format = DEMAND.new(groups: [:style, :project], pins: [image])

    Expect
    (tests | format) == DEMAND.new(groups: [:test, :build, :project, :style], pins: [image])
    (DEMAND::NONE | format) == format
  end

  test "value semantics: equal by groups and pins" do
    Expect
    assert_value_semantics(
      DEMAND.new(groups: [:shell], pins: [ID.new(integration: :image, name: "a")]),
      equal_to: DEMAND.new(groups: [:shell], pins: [ID.new(integration: :image, name: "a")]),
      unequal_to: [DEMAND.new(groups: [:shell]), DEMAND::NONE],
    )
  end
end
