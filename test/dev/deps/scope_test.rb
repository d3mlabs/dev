# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/scope"

transform!(RSpock::AST::Transformation)
class Dev::Deps::ScopeTest < Minitest::Test
  test "defaults to the root group, all hosts, all envs" do
    Given "a scope with no explicit context"
    scope = Dev::Deps::Scope.new

    Expect "group defaults to the root group; host/env are the all-encompassing empty form"
    scope.group == Dev::Deps::Scope::ROOT_GROUP
    scope.group == :project
    scope.host.nil?
    scope.env.nil?
  end

  test "coerces host to a symbol and env to a string at construction" do
    Given "a scope built from DSL-flavored inputs"
    scope = Dev::Deps::Scope.new(group: :build, host: "darwin", env: :ci)

    Expect
    scope.group == :build
    scope.host == :darwin
    scope.env == "ci"
  end

  test "is value-equal, so inherited scopes compare cleanly" do
    Given "two scopes built independently from the same context"
    a = Dev::Deps::Scope.new(group: :build, host: :linux, env: "ci")
    b = Dev::Deps::Scope.new(group: :build, host: :linux, env: "ci")

    Expect
    a == b
    { a => 1 }.key?(b)
  end

  test "projects host and env into install-scoping metadata" do
    Given "a fully-pinned scope"
    scope = Dev::Deps::Scope.new(group: :build, host: :darwin, env: "ci")

    Expect "host and env serialize; group does not (it is a first-class pin field)"
    scope.to_metadata == { "host" => "darwin", "env" => "ci" }
  end

  test "projects nothing for the all-hosts, all-envs scope" do
    Given "a default scope"
    scope = Dev::Deps::Scope.new(group: :game)

    Expect "the projection is empty — no absent keys smuggled in"
    scope.to_metadata == {}
  end

  test "under: a need's scope placed under its user's takes the user's group and narrows host and env" do
    Given "a need gated #{need_host.inspect}/#{need_env.inspect} under a user scoped #{parent_host.inspect}/#{parent_env.inspect}"
    need = Dev::Deps::Scope.new(group: :app, host: need_host, env: need_env)
    parent = Dev::Deps::Scope.new(group: :editor, host: parent_host, env: parent_env)

    When "placing the need under the user"
    result = need.under(parent)

    Then "the group is the user's; each axis is whichever side is narrower"
    result == Dev::Deps::Scope.new(group: :editor, host: expected_host, env: expected_env)

    Where
    need_host | need_env | parent_host | parent_env | expected_host | expected_env
    nil       | nil      | nil         | nil        | nil           | nil
    :darwin   | nil      | nil         | nil        | :darwin       | nil
    nil       | nil      | :darwin     | "ci"       | :darwin       | "ci"
    :darwin   | "dev"    | :darwin     | nil        | :darwin       | "dev"
  end

  test "under: disjoint hosts or envs have no intersection — the need does not apply" do
    Given "a need and a user gated to different #{axis}"
    need = Dev::Deps::Scope.new(**need_axes)
    parent = Dev::Deps::Scope.new(**parent_axes)

    Expect
    need.under(parent).nil?

    Where
    axis    | need_axes          | parent_axes
    "hosts" | { host: :darwin }  | { host: :linux }
    "envs"  | { env: "ci" }      | { env: "dev" }
    "environments" | { environment: Dev::Deps::Environment::Host.new(os: :darwin) } | { environment: Dev::Deps::Environment::Image.new(name: "app-linux") }
  end

  test "environment: a row inside a block carries the block's environment; outside every block it is universal (dev#875)" do
    Given "a scope of a row inside `image \"app-linux\"` and one of a universal row"
    placed = Dev::Deps::Scope.new(group: :build, environment: Dev::Deps::Environment::Image.new(name: "app-linux"))
    universal = Dev::Deps::Scope.new(group: :build)

    Expect "the environment is a member of identity; nil is universal"
    placed.environment == Dev::Deps::Environment::Image.new(name: "app-linux")
    universal.environment.nil?
    placed != universal
    placed == Dev::Deps::Scope.new(group: :build, environment: Dev::Deps::Environment::Image.new(name: "app-linux"))
  end

  test "under: a need inherits its user's environment; a need placed itself keeps its own under a universal user" do
    Given "a need and a user"
    need = Dev::Deps::Scope.new(group: :app, environment: need_environment)
    parent = Dev::Deps::Scope.new(group: :editor, environment: parent_environment)

    Expect
    need.under(parent) == Dev::Deps::Scope.new(group: :editor, environment: expected)

    Where
    need_environment | parent_environment | expected
    nil | Dev::Deps::Environment::Host.new(os: :darwin) | Dev::Deps::Environment::Host.new(os: :darwin)
    Dev::Deps::Environment::Host.new(os: :darwin) | nil | Dev::Deps::Environment::Host.new(os: :darwin)
    Dev::Deps::Environment::Host.new(os: :darwin) | Dev::Deps::Environment::Host.new(os: :darwin) | Dev::Deps::Environment::Host.new(os: :darwin)
  end

  test "to_metadata projects host and env only: a pin's environments are the union over its rows, stamped by the resolver" do
    Given "a placed scope"
    scope = Dev::Deps::Scope.new(group: :build, host: :linux, environment: Dev::Deps::Environment::Image.new(name: "app-linux"))

    Expect
    scope.to_metadata == { "host" => "linux" }
  end
end
