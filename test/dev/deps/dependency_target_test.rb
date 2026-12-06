# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/dependency_target"

transform!(RSpock::AST::Transformation)
class Dev::Deps::DependencyTargetTest < Minitest::Test
  test "a target is named <dependency>[-<role>][-<platform>], a segment present exactly when given (dev#837)" do
    Expect
    Dev::Deps::DependencyTarget.new(dependency: "SML", role:, platform:).name == name
    Dev::Deps::DependencyTarget.new(dependency: "SML", role:, platform:).to_s == name

    Where
    role     | platform                          | name
    nil      | nil                               | "SML"
    nil      | Dev::Lifecycle::Platform::Win64   | "SML-win64"
    "server" | Dev::Lifecycle::Platform::Win64   | "SML-server-win64"
    "server" | Dev::Lifecycle::Platform::Linux64 | "SML-server-linux64"
    "server" | nil                               | "SML-server"
  end

  test "parse reads #{name.inspect} back against its dependency: the last segment is the platform when it is one of dev's ids, the rest the role" do
    When
    target = Dev::Deps::DependencyTarget.parse(name, dependency: "SML")

    Then
    target == Dev::Deps::DependencyTarget.new(dependency: "SML", role:, platform:)
    target.name == name

    Where
    name                        | role               | platform
    "SML"                       | nil                | nil
    "SML-win64"                 | nil                | Dev::Lifecycle::Platform::Win64
    "SML-server-linux64"        | "server"           | Dev::Lifecycle::Platform::Linux64
    "SML-server"                | "server"           | nil
    "SML-dedicated-server-macos" | "dedicated-server" | Dev::Lifecycle::Platform::Macos
  end

  test "a dependency whose own name carries dashes is read whole: the name is the first segment, however it is spelled" do
    When
    target = Dev::Deps::DependencyTarget.parse("Area-Actions-server-win64", dependency: "Area-Actions")

    Then
    target.dependency == "Area-Actions"
    target.role == "server"
    target.platform == Dev::Lifecycle::Platform::Win64
  end

  test "a name that is not the dependency's — #{name.inspect} for SML — is refused with the dependency named" do
    When
    Dev::Deps::DependencyTarget.parse(name, dependency: "SML")

    Then
    e = raises Dev::Deps::DependencyTarget::NotOfDependencyError
    e.message == "#{name.inspect} is not a target of SML"

    Where
    name
    "Snappy-win64"
    "SMLX"
    "sml-win64"
  end

  test "is a value" do
    Expect
    Dev::Deps::DependencyTarget.new(dependency: "SML", role: "server", platform: Dev::Lifecycle::Platform::Linux64) ==
      Dev::Deps::DependencyTarget.parse("SML-server-linux64", dependency: "SML")
    Dev::Deps::DependencyTarget.new(dependency: "SML") != Dev::Deps::DependencyTarget.new(dependency: "SML", role: "server")
  end
end
