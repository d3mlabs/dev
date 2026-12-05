# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "support/lifecycle_fixtures"

transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::TargetTest < Minitest::Test
  include LifecycleFixtures

  test "a target names itself as <declaration>[-<platform>[-<config>]], each segment present iff the declaration has the axis" do
    Expect
    Dev::Lifecycle::Target.new(
      declaration: client_declaration, platform: PLATFORM::Linux64, config: CONFIG::Release,
    ).name == "cellbound-3d-linux64-release"
    Dev::Lifecycle::Target.new(declaration: gem_declaration).name == "rspock"
    Dev::Lifecycle::Target.new(declaration: gem_declaration).to_s == "rspock"
  end

  test "Target.parse reads a fully-qualified name back through the grammar: #{name}" do
    When
    parsed = Dev::Lifecycle::Target.parse(name, all_declarations)

    Then
    parsed.name == name
    parsed.declaration.name == declared_name
    [parsed.platform, parsed.config] == [platform, config]

    Where
    name                                    | declared_name             | platform                                 | config
    "cellbound-3d-win64-dev"                | "cellbound-3d"            | LifecycleFixtures::PLATFORM::Win64       | LifecycleFixtures::CONFIG::Development
    "cellbound-3d-linux64-release"          | "cellbound-3d"            | LifecycleFixtures::PLATFORM::Linux64     | LifecycleFixtures::CONFIG::Release
    "cellbound-3d-steamworks-win64-release" | "cellbound-3d-steamworks" | LifecycleFixtures::PLATFORM::Win64       | LifecycleFixtures::CONFIG::Release
    "cellbound-3d-server-linux64-dev"       | "cellbound-3d-server"     | LifecycleFixtures::PLATFORM::Linux64     | LifecycleFixtures::CONFIG::Development
    "rspock"                                | "rspock"                  | nil                                      | nil
  end

  test "Target.parse refuses a pattern that omits a declared axis" do
    When
    Dev::Lifecycle::Target.parse("cellbound-3d-win64", all_declarations)

    Then
    error = raises(Dev::Lifecycle::TargetPattern::PartialPatternError)
    error.message.include?("over 2 targets (cellbound-3d-win64-dev, cellbound-3d-win64-release)")
  end

  test "an axis is present exactly when the declaration has it, and holds one of its values: #{declared_name} × #{platform_id.inspect} × #{config_id.inspect}" do
    Given
    declaration = all_declarations.find { |candidate| candidate.name == declared_name }

    When
    Dev::Lifecycle::Target.new(
      declaration: declaration,
      platform: platform_id && PLATFORM.parse(platform_id),
      config: config_id && CONFIG.parse(config_id),
    )

    Then
    error = raises(error_class)
    error.message.include?(message)

    Where
    declared_name             | platform_id | config_id | error_class | message
    "cellbound-3d"            | nil         | "release" | Dev::Lifecycle::Target::PlatformMismatchError | "declares platforms (win64, linux64)"
    "rspock"                  | "win64"     | nil       | Dev::Lifecycle::Target::PlatformMismatchError | "declares no platforms"
    "cellbound-3d-server"     | "win64"     | "release" | Dev::Lifecycle::Target::PlatformMismatchError | "does not declare platform 'win64' (declared: linux64)"
    "cellbound-3d"            | "win64"     | nil       | Dev::Lifecycle::Target::ConfigMismatchError   | "declares configs (dev, release)"
    "rspock"                  | nil         | "release" | Dev::Lifecycle::Target::ConfigMismatchError   | "declares no configs"
    "cellbound-3d-steamworks" | "win64"     | "debug"   | Dev::Lifecycle::Target::ConfigMismatchError   | "does not declare config 'debug' (declared: release)"
  end

  test "targets are values: equal by declaration and axes, usable as hash keys" do
    Expect
    target("cellbound-3d-win64-dev") == target("cellbound-3d-win64-dev")
    target("cellbound-3d-win64-dev").hash == target("cellbound-3d-win64-dev").hash
    target("cellbound-3d-win64-dev") != target("cellbound-3d-win64-release")
    { target("rspock") => 1 }.key?(target("rspock"))
  end
end
