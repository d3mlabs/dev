# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/demand"
require "dev/deps/dependency_target"
require "dev/deps/dependency_target_selection"
require "dev/lifecycle/platform"
require "support/value_semantics_assertions"

transform!(RSpock::AST::Transformation)
class Dev::Deps::DependencyTargetSelectionTest < Minitest::Test
  include ValueSemanticsAssertions

  SELECTION = Dev::Deps::DependencyTargetSelection
  DEMAND = Dev::Deps::Demand
  PLATFORM = Dev::Lifecycle::Platform

  def target(name)
    Dev::Deps::DependencyTarget.parse(name, dependency: "SML")
  end

  test "fetches a target of a selected platform, and a platform-less target everywhere; leaves the rest in the lock (dev#839)" do
    Given "an install on a Linux host asked for a win64 build"
    selection = SELECTION.new(platforms: [PLATFORM::Linux64, PLATFORM::Win64])

    Expect
    selection.fetches?(target("SML-server-linux64"), group: :runtime)
    selection.fetches?(target("SML-win64"), group: :runtime)
    selection.fetches?(target("SML-server-win64"), group: :runtime)
    selection.fetches?(target("SML"), group: :runtime)
    !SELECTION.new(platforms: [PLATFORM::Linux64]).fetches?(target("SML-win64"), group: :runtime)
    SELECTION.new(platforms: []).fetches?(target("SML"), group: :runtime)
  end

  test "a group's own platforms fetch that group's targets and no other's: the exporter's platform along a cross edge (dev#878)" do
    Given "a win64 build on a Linux host running the linux64 pak tool, whose runtime group the edge reaches at linux64"
    selection = SELECTION.for(
      executes: PLATFORM::Linux64,
      demand: DEMAND.new(groups: { build: [PLATFORM::Win64], project: [PLATFORM::Win64, PLATFORM::Linux64], pak: [PLATFORM::Linux64] }),
    )

    Expect
    selection.fetches?(target("SML-win64"), group: :project)
    selection.fetches?(target("SML-server-linux64"), group: :project)
    selection.fetches?(target("SML-server-linux64"), group: :pak)
    !selection.fetches?(target("SML-win64"), group: :pak)
    !selection.fetches?(target("SML-win64"), group: :style)
    selection.fetches?(target("SML"), group: :style)
    selection.platforms_for(:pak) == [PLATFORM::Linux64]
    selection.platforms_for(:build) == [PLATFORM::Linux64, PLATFORM::Win64]
    selection.platforms_for(:style) == [PLATFORM::Linux64]
  end

  test "for: what the environment executes first, then what the whole ask builds for, each platform once, each group's own kept" do
    Expect
    SELECTION.for(executes: PLATFORM::Macos, demand: DEMAND.new(platforms: [PLATFORM::Linux64, PLATFORM::Macos])) ==
      SELECTION.new(platforms: [PLATFORM::Macos, PLATFORM::Linux64])
    SELECTION.for(executes: PLATFORM::Linux64, demand: DEMAND::NONE) == SELECTION.new(platforms: [PLATFORM::Linux64])
    SELECTION.for(executes: PLATFORM::Linux64, demand: DEMAND.new(groups: { pak: [PLATFORM::Win64] })) ==
      SELECTION.new(platforms: [PLATFORM::Linux64], groups: { pak: [PLATFORM::Win64] })
  end

  test "ALL fetches a target of every platform, whatever its group — the whole lock, where no environment is read" do
    Expect
    PLATFORM.values.all? { |platform| SELECTION::ALL.fetches?(target("SML-#{platform}"), group: :project) }
    SELECTION::ALL.fetches?(target("SML"), group: :project)
  end

  test "platforms_for is the platform ids a group's targets are fetched for, in order, for the line that says what an install is for" do
    Given
    selection = SELECTION.new(platforms: [PLATFORM::Linux64, PLATFORM::Win64], groups: { pak: [PLATFORM::Macos, PLATFORM::Win64] })

    Expect
    selection.platforms_for(:project) == [PLATFORM::Linux64, PLATFORM::Win64]
    selection.platforms_for(:pak) == [PLATFORM::Linux64, PLATFORM::Win64, PLATFORM::Macos]
  end

  test "value semantics: equal by platforms and the groups' own" do
    Expect
    assert_value_semantics(
      SELECTION.new(platforms: [PLATFORM::Linux64], groups: { pak: [PLATFORM::Win64] }),
      equal_to: SELECTION.new(platforms: [PLATFORM::Linux64, PLATFORM::Linux64], groups: { pak: [PLATFORM::Win64, PLATFORM::Win64] }),
      unequal_to: [SELECTION.new(platforms: [PLATFORM::Linux64]), SELECTION.new(platforms: [PLATFORM::Win64]), SELECTION::ALL],
    )
  end
end
