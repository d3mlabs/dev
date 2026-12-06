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
    selection.fetches?(target("SML-server-linux64"))
    selection.fetches?(target("SML-win64"))
    selection.fetches?(target("SML-server-win64"))
    selection.fetches?(target("SML"))
    !SELECTION.new(platforms: [PLATFORM::Linux64]).fetches?(target("SML-win64"))
    SELECTION.new(platforms: []).fetches?(target("SML"))
  end

  test "for: what the environment executes first, then what the demand's targets build for, each platform once" do
    Expect
    SELECTION.for(executes: PLATFORM::Macos, demand: DEMAND.new(platforms: [PLATFORM::Linux64, PLATFORM::Macos])) ==
      SELECTION.new(platforms: [PLATFORM::Macos, PLATFORM::Linux64])
    SELECTION.for(executes: PLATFORM::Linux64, demand: DEMAND::NONE) == SELECTION.new(platforms: [PLATFORM::Linux64])
  end

  test "ALL fetches a target of every platform — the whole lock, where no environment is read" do
    Expect
    PLATFORM.values.all? { |platform| SELECTION::ALL.fetches?(target("SML-#{platform}")) }
    SELECTION::ALL.fetches?(target("SML"))
  end

  test "to_s is the platform ids in order, for the line that says what an install is for" do
    Expect
    SELECTION.new(platforms: [PLATFORM::Linux64, PLATFORM::Win64]).to_s == "linux64, win64"
  end

  test "value semantics: equal by platforms" do
    Expect
    assert_value_semantics(
      SELECTION.new(platforms: [PLATFORM::Linux64]),
      equal_to: SELECTION.new(platforms: [PLATFORM::Linux64, PLATFORM::Linux64]),
      unequal_to: [SELECTION.new(platforms: [PLATFORM::Win64]), SELECTION::ALL],
    )
  end
end
