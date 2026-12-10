# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/scope"

transform!(RSpock::AST::Transformation)
class Dev::Deps::ScopeTest < Minitest::Test
  MAC_HOST = Dev::Deps::Environment::Host.new(os: :darwin)
  LINUX_IMAGE = Dev::Deps::Environment::Image.new(name: "app-linux")

  test "defaults to the root group, every environment, all envs" do
    Given "a scope with no explicit context"
    scope = Dev::Deps::Scope.new

    Expect "group defaults to the root group; environment/env are the all-encompassing empty form"
    scope.group == Dev::Deps::Scope::ROOT_GROUP
    scope.group == :project
    scope.environment.nil?
    scope.env.nil?
  end

  test "coerces env to a string at construction" do
    Given "a scope built from DSL-flavored inputs"
    scope = Dev::Deps::Scope.new(group: :build, env: :ci)

    Expect
    scope.group == :build
    scope.env == "ci"
  end

  test "is value-equal, so inherited scopes compare cleanly" do
    Given "two scopes built independently from the same context"
    a = Dev::Deps::Scope.new(group: :build, environment: MAC_HOST, env: "ci")
    b = Dev::Deps::Scope.new(group: :build, environment: MAC_HOST, env: "ci")

    Expect
    a == b
    { a => 1 }.key?(b)
  end

  test "projects env into install-scoping metadata" do
    Given "a fully-pinned scope"
    scope = Dev::Deps::Scope.new(group: :build, environment: MAC_HOST, env: "ci")

    Expect "env serializes; group does not (it is a first-class pin field)"
    scope.to_metadata == { "env" => "ci" }
  end

  test "projects nothing for the all-envs scope" do
    Given "a default scope"
    scope = Dev::Deps::Scope.new(group: :game)

    Expect "the projection is empty — no absent keys smuggled in"
    scope.to_metadata == {}
  end

  test "under: a need's scope placed under its user's takes the user's group and narrows environment and env" do
    Given "a need in #{need_environment.inspect}/#{need_env.inspect} under a user scoped #{parent_environment.inspect}/#{parent_env.inspect}"
    need = Dev::Deps::Scope.new(group: :app, environment: need_environment, env: need_env)
    parent = Dev::Deps::Scope.new(group: :editor, environment: parent_environment, env: parent_env)

    When "placing the need under the user"
    result = need.under(parent)

    Then "the group is the user's; each axis is whichever side is narrower"
    result == Dev::Deps::Scope.new(group: :editor, environment: expected_environment, env: expected_env)

    Where
    need_environment | need_env | parent_environment | parent_env | expected_environment | expected_env
    nil              | nil      | nil                | nil        | nil                  | nil
    MAC_HOST         | nil      | nil                | nil        | MAC_HOST             | nil
    nil              | nil      | MAC_HOST           | "ci"       | MAC_HOST             | "ci"
    MAC_HOST         | "dev"    | MAC_HOST           | nil        | MAC_HOST             | "dev"
  end

  test "under: disjoint environments or envs have no intersection — the need does not apply" do
    Given "a need and a user gated to different #{axis}"
    need = Dev::Deps::Scope.new(**need_axes)
    parent = Dev::Deps::Scope.new(**parent_axes)

    Expect
    need.under(parent).nil?

    Where
    axis           | need_axes                    | parent_axes
    "envs"         | { env: "ci" }                | { env: "dev" }
    "environments" | { environment: MAC_HOST }    | { environment: LINUX_IMAGE }
  end

  test "environment: a row inside a block carries the block's environment; outside every block it is universal (dev#875)" do
    Given "a scope of a row inside `image \"app-linux\"` and one of a universal row"
    placed = Dev::Deps::Scope.new(group: :build, environment: LINUX_IMAGE)
    universal = Dev::Deps::Scope.new(group: :build)

    Expect "the environment is a member of identity; nil is universal"
    placed.environment == LINUX_IMAGE
    universal.environment.nil?
    placed != universal
    placed == Dev::Deps::Scope.new(group: :build, environment: LINUX_IMAGE)
  end

  test "to_metadata projects env only: a pin's environments are the union over its rows, stamped by the resolver" do
    Given "a placed scope"
    scope = Dev::Deps::Scope.new(group: :build, env: "ci", environment: LINUX_IMAGE)

    Expect
    scope.to_metadata == { "env" => "ci" }
  end

  test "universal: the scope with no environment, group and env kept" do
    Given "a placed scope"
    scope = Dev::Deps::Scope.new(group: :build, env: "ci", environment: LINUX_IMAGE)

    Expect
    scope.universal == Dev::Deps::Scope.new(group: :build, env: "ci")
  end
end
