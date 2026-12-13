# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/environment"
require "dev/deps/placement"
require "dev/deps/scope"

# Where a pin is held: its group, the environments holding it, its env.
transform!(RSpock::AST::Transformation)
class Dev::Deps::PlacementTest < Minitest::Test
  PLACEMENT = Dev::Deps::Placement
  DARWIN = Dev::Deps::Environment::Host.new(os: :darwin)
  LINUX = Dev::Deps::Environment::Host.new(os: :linux)
  IMAGE = Dev::Deps::Environment::Image.new(name: "app-linux")

  test "a placement is a value: equal by group, environments and env" do
    Expect
    PLACEMENT.new(group: :build, environments: Set[DARWIN], env: "ci") == PLACEMENT.new(group: :build, environments: Set[DARWIN], env: "ci")
    PLACEMENT.new(group: :build) == PLACEMENT.new(group: :build, environments: nil, env: nil)
    PLACEMENT.new(group: :build) != PLACEMENT.new(group: :test)
    PLACEMENT.new(group: :build, environments: Set[DARWIN]) != PLACEMENT.new(group: :build)
  end

  test "a universal placement is held everywhere; a held one only where held" do
    Expect
    PLACEMENT.new(group: :build).held_in?(DARWIN)
    PLACEMENT.new(group: :build, environments: Set[DARWIN, IMAGE]).held_in?(DARWIN)
    PLACEMENT.new(group: :build, environments: Set[DARWIN, IMAGE]).held_in?(IMAGE)
    !PLACEMENT.new(group: :build, environments: Set[DARWIN, IMAGE]).held_in?(LINUX)
  end

  test "the scope a placement reads as is its group and env: the environments are a set beside it" do
    Expect
    PLACEMENT.new(group: :build, environments: Set[DARWIN], env: "ci").scope == Dev::Deps::Scope.new(group: :build, env: "ci")
  end

  test "placing on an env, and holding in environments, each return a new placement" do
    Given
    universal = PLACEMENT.new(group: :build)

    Expect
    universal.with_env("ci") == PLACEMENT.new(group: :build, env: "ci")
    universal.with_env(nil) == universal
    universal.held_by(Set[DARWIN]) == PLACEMENT.new(group: :build, environments: Set[DARWIN])
    universal.held_by(Set[]) == universal
    universal.environments.nil?
  end
end
