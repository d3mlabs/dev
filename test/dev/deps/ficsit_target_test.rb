# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/dependency_target"
require "dev/deps/ficsit_target"

transform!(RSpock::AST::Transformation)
class Dev::Deps::FicsitTargetTest < Minitest::Test
  test "parse reads SMR's three target names and spells them back" do
    Expect
    Dev::Deps::FicsitTarget.parse(name) == target
    target.to_s == name

    Where
    name            | target
    "Windows"       | Dev::Deps::FicsitTarget::Windows
    "WindowsServer" | Dev::Deps::FicsitTarget::WindowsServer
    "LinuxServer"   | Dev::Deps::FicsitTarget::LinuxServer
  end

  test "a name outside the set is refused with the set listed" do
    When
    Dev::Deps::FicsitTarget.parse("windows")

    Then
    e = raises Dev::Deps::UnknownFicsitTargetError
    e.message == 'unknown ficsit target "windows" (expected Windows, WindowsServer, LinuxServer)'
  end

  test "#{smr} is #{name} in dev's target grammar, and reads back (dev#837): the client is the mod, a server a role on its platform" do
    Given "the SMR target"
    target = Dev::Deps::FicsitTarget.parse(smr)

    Expect "one table, both ways"
    target.dependency_target("SML").name == name
    Dev::Deps::FicsitTarget.of_dependency_target(Dev::Deps::DependencyTarget.parse(name, dependency: "SML")) == target

    Where
    smr             | name
    "Windows"       | "SML-win64"
    "WindowsServer" | "SML-server-win64"
    "LinuxServer"   | "SML-server-linux64"
  end

  test "a dependency target no SMR target answers to — #{name} — is refused naming the mod's three" do
    When
    Dev::Deps::FicsitTarget.of_dependency_target(Dev::Deps::DependencyTarget.parse(name, dependency: "SML"))

    Then
    e = raises Dev::Deps::UnknownFicsitTargetError
    e.message == "#{name} names no ficsit target (expected SML-win64, SML-server-win64, SML-server-linux64)"

    Where
    name
    "SML"
    "SML-linux64"
    "SML-server-macos"
    "SML-client-win64"
  end
end
