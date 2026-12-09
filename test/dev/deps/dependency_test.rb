# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/dependency"
require "dev/deps/package_id"
require "dev/deps/scope"

transform!(RSpock::AST::Transformation)
class Dev::Deps::DependencyTest < Minitest::Test
  test "creates a dependency with all required fields" do
    When "all fields specified"
    dep = Dev::Deps::Dependency.new(
      name: "boost",
      integration: :cmake,
      group: :app,
      version: "1.90.0",
      hash: "SHA256=deadbeef",
      metadata: { url: "https://example.com/boost.tar.gz" },
    )

    Then
    dep.name == "boost"
    dep.integration == :cmake
    dep.group == :app
    dep.version == "1.90.0"
    dep.hash == "SHA256=deadbeef"
    dep.metadata == { url: "https://example.com/boost.tar.gz" }
    dep.dependencies == []
  end

  test "source defaults to none: a pin the lock cannot hold by reference" do
    When "no source is given"
    dep = Dev::Deps::Dependency.new(name: "boost", integration: :cmake, group: :app, version: "1.90.0", hash: nil, metadata: {})

    Then
    dep.source.nil?
    dep.unkeepable?
  end

  test "unkeepable? is a versioned pin without a source: #{description}" do
    Expect
    Dev::Deps::Dependency.new(name: "x", integration: :pip, group: :app, version:, hash: nil, source:, metadata: {}).unkeepable? == unkeepable

    Where
    description                        | version    | source       | unkeepable
    "a sourced pin is keepable"        | "5.9.0"    | "x==5.9.0"   | false
    "a sourceless pin is not"          | "15400000" | nil          | true
    "an unversioned pin has no keep"   | nil        | nil          | false
  end

  test "dependency is frozen (immutable)" do
    Given "a dependency"
    dep = Dev::Deps::Dependency.new(
      name: "boost",
      integration: :cmake,
      group: :app,
      version: "1.90.0",
      hash: "SHA256=deadbeef",
      metadata: {},
    )

    Expect
    dep.frozen?
  end

  test "two dependencies with same fields are equal" do
    Given "identical attributes"
    attrs = { name: "boost", integration: :cmake, group: :app, version: "1.90.0", hash: "SHA256=deadbeef", metadata: {} }

    When
    dep_a = Dev::Deps::Dependency.new(**attrs)
    dep_b = Dev::Deps::Dependency.new(**attrs)

    Then
    dep_a == dep_b
    dep_a.eql?(dep_b)
    dep_a.hash == dep_b.hash
  end

  test "two dependencies with different fields are not equal" do
    Given "different versions"
    base = { name: "boost", integration: :cmake, group: :app, version: "1.90.0", hash: "SHA256=deadbeef", metadata: {} }

    When
    dep_a = Dev::Deps::Dependency.new(**base)
    dep_b = Dev::Deps::Dependency.new(**base.merge(version: "2.0.0"))

    Then
    dep_a != dep_b
  end

  test "metadata defaults to empty hash when nil" do
    When "nil metadata is passed"
    dep = Dev::Deps::Dependency.new(
      name: "luaunit",
      integration: :luarocks,
      group: :test,
      version: "3.5-1",
      hash: "SHA256=abc",
      metadata: nil,
    )

    Then
    dep.metadata.nil?
  end

  test "dependency can be deconstructed to a hash" do
    Given "a fully-populated dependency"
    dep = Dev::Deps::Dependency.new(
      name: "boost",
      integration: :cmake,
      group: :app,
      version: "1.90.0",
      hash: "SHA256=deadbeef",
      metadata: { url: "https://example.com/boost.tar.gz" },
    )

    When
    h = dep.to_h

    Then
    h[:name] == "boost"
    h[:integration] == :cmake
    h[:group] == :app
    h[:version] == "1.90.0"
    h[:hash] == "SHA256=deadbeef"
    h[:metadata] == { url: "https://example.com/boost.tar.gz" }
  end

  test "dependencies field stores transitive deps" do
    Given "a dependency with transitive deps"
    transitive = [{ name: "zlib", requirement: ">= 1.0" }]

    When
    dep = Dev::Deps::Dependency.new(
      name: "boost",
      integration: :cmake,
      group: :app,
      version: "1.90.0",
      hash: "SHA256=deadbeef",
      metadata: {},
      dependencies: transitive,
    )

    Then
    dep.dependencies == transitive
  end

  test "post_install defaults to nil" do
    When "creating a dependency without post_install"
    dep = Dev::Deps::Dependency.new(
      name: "boost", integration: :cmake, group: :app,
      version: "1.90.0", hash: "SHA256=deadbeef", metadata: {},
    )

    Then
    dep.post_install.nil?
  end

  test "post_install stores a callable" do
    Given "a lambda hook"
    hook = ->(dep, root) {}

    When "creating a dependency with post_install"
    dep = Dev::Deps::Dependency.new(
      name: "gtest", integration: :cmake, group: :test,
      version: "v1.17.0", hash: nil, metadata: {},
      post_install: hook,
    )

    Then
    dep.post_install == hook
  end

  test "with() creates a copy with overridden post_install" do
    Given "a dependency without post_install"
    dep = Dev::Deps::Dependency.new(
      name: "gtest", integration: :cmake, group: :test,
      version: "v1.17.0", hash: nil, metadata: {},
    )
    hook = ->(dep, root) {}

    When "using with() to add post_install"
    updated = dep.with(post_install: hook)

    Then
    updated.post_install == hook
    dep.post_install.nil?
    updated.name == "gtest"
  end

  test "post_install is included in to_h" do
    Given "a dependency with post_install"
    hook = ->(dep, root) {}
    dep = Dev::Deps::Dependency.new(
      name: "gtest", integration: :cmake, group: :test,
      version: "v1.17.0", hash: nil, metadata: {},
      post_install: hook,
    )

    When "deconstructing to a hash"
    h = dep.to_h

    Then
    h[:post_install] == hook
  end

  test "scope reads back the scope the pin was minted under: its group, and the host/env it carries" do
    Given
    scoped = Dev::Deps::Dependency.new(name: "xcodes", integration: :brew, group: :build, version: "1.6.2", hash: nil,
      metadata: { "tap" => "xcodesorg/made", "host" => "darwin", "env" => "ci" })
    bare = Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "4.4.4", hash: nil, metadata: {})

    Expect
    scoped.scope == Dev::Deps::Scope.new(group: :build, host: :darwin, env: "ci")
    bare.scope == Dev::Deps::Scope.new(group: :build)
  end

  test "environments reads the lock's `environments` block: the set holding the pin, nil for a universal pin (dev#875)" do
    Given "a pin two blocks hold and a universal one"
    held = Dev::Deps::Dependency.new(name: "zstd", integration: :brew, group: :build, version: "1.5.7", hash: nil,
      metadata: { "environments" => { "host" => ["darwin"], "image" => ["app-linux"] } })
    universal = Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "4.4.4", hash: nil, metadata: {})

    Expect
    held.environments == Set[Dev::Deps::Environment::Host.new(os: :darwin), Dev::Deps::Environment::Image.new(name: "app-linux")]
    universal.environments.nil?
  end

  test "held_in? is whether an install in an environment places the pin: a universal pin everywhere, a held one only where held" do
    Given
    held = Dev::Deps::Dependency.new(name: "zstd", integration: :brew, group: :build, version: "1.5.7", hash: nil,
      metadata: { "environments" => { "image" => ["app-linux"] } })
    universal = Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "4.4.4", hash: nil, metadata: {})
    linux_image = Dev::Deps::Environment::Image.new(name: "app-linux")
    mac = Dev::Deps::Environment::Host.new(os: :darwin)

    Expect
    held.held_in?(linux_image)
    !held.held_in?(mac)
    universal.held_in?(linux_image)
    universal.held_in?(mac)
  end

  test "id is the pin's identity in the lock: its integration and name" do
    Given
    dep = Dev::Deps::Dependency.new(name: "cmake", integration: :brew, group: :build, version: "4.4.4", hash: nil, metadata: {})

    Expect
    dep.id == Dev::Deps::PackageId.new(integration: :brew, name: "cmake")
  end
end
