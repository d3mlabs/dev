# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "support/lifecycle_fixtures"

transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::TargetPatternTest < Minitest::Test
  include LifecycleFixtures

  test "a pattern expands over the axes it omits, and is fully qualified only when every declared axis is given: #{name}" do
    When
    pattern = Dev::Lifecycle::TargetPattern.parse(name, all_declarations)

    Then
    pattern.name == name
    pattern.targets.map(&:name) == expanded
    pattern.fully_qualified? == fully

    Where
    name                                    | fully | expanded
    "cellbound-3d"                          | false | ["cellbound-3d-win64-dev", "cellbound-3d-win64-release", "cellbound-3d-linux64-dev", "cellbound-3d-linux64-release"]
    "cellbound-3d-win64"                    | false | ["cellbound-3d-win64-dev", "cellbound-3d-win64-release"]
    "cellbound-3d-release"                  | false | ["cellbound-3d-win64-release", "cellbound-3d-linux64-release"]
    "cellbound-3d-linux64-dev"              | true  | ["cellbound-3d-linux64-dev"]
    "cellbound-3d-steamworks"               | false | ["cellbound-3d-steamworks-win64-release"]
    "cellbound-3d-steamworks-win64-release" | true  | ["cellbound-3d-steamworks-win64-release"]
    "rspock"                                | true  | ["rspock"]
  end

  test "the longest declared target prefix wins, so a longer-named sibling is never read as the shorter target plus segments" do
    When
    pattern = Dev::Lifecycle::TargetPattern.parse("cellbound-3d-steamworks-win64", all_declarations)

    Then
    pattern.declaration == steamworks_declaration
    pattern.platform == PLATFORM::Win64
    pattern.config.nil?
  end

  test "target names the one target of a fully-qualified pattern" do
    Expect
    Dev::Lifecycle::TargetPattern.parse("cellbound-3d-steamworks-win64-release", all_declarations).target.name ==
      "cellbound-3d-steamworks-win64-release"
    Dev::Lifecycle::TargetPattern.parse("rspock", all_declarations).target.name == "rspock"
  end

  test "target refuses a pattern that omits a declared axis — even one spanning a single target — listing what it spans: #{name}" do
    When
    Dev::Lifecycle::TargetPattern.parse(name, all_declarations).target

    Then
    error = raises(Dev::Lifecycle::TargetPattern::PartialPatternError)
    error.message.include?(message)

    Where
    name                      | message
    "cellbound-3d-dev"        | "'cellbound-3d-dev' omits a declared axis: it is a pattern over 2 targets (cellbound-3d-win64-dev, cellbound-3d-linux64-dev)"
    "cellbound-3d-steamworks" | "'cellbound-3d-steamworks' omits a declared axis: it is a pattern over 1 target (cellbound-3d-steamworks-win64-release)"
  end

  test "on_platform supplies the platform a bare name omits when the declaration declares it — what a `depends_on:` name means from a target on that platform (dev#878): #{name} from #{platform&.serialize || "no platform"}" do
    Expect
    Dev::Lifecycle::TargetPattern.parse(name, all_declarations).on_platform(platform).name == narrowed

    Where
    name                      | platform          | narrowed
    "cellbound-3d-dev"        | PLATFORM::Win64   | "cellbound-3d-win64-dev"
    "cellbound-3d-dev"        | PLATFORM::Linux64 | "cellbound-3d-linux64-dev"
    "cellbound-3d-server-dev" | PLATFORM::Linux64 | "cellbound-3d-server-linux64-dev"
    "cellbound-3d-win64-dev"  | PLATFORM::Linux64 | "cellbound-3d-win64-dev"
    "cellbound-3d-dev"        | PLATFORM::Macos   | "cellbound-3d-dev"
    "cellbound-3d-dev"        | nil               | "cellbound-3d-dev"
    "rspock"                  | PLATFORM::Macos   | "rspock"
  end

  test "matches? admits a build of the same target whose given axes agree" do
    Given
    pattern = Dev::Lifecycle::TargetPattern.parse("cellbound-3d-release", all_declarations)

    Expect
    pattern.matches?(target("cellbound-3d-win64-release"))
    pattern.matches?(target("cellbound-3d-linux64-release"))
    !pattern.matches?(target("cellbound-3d-win64-dev"))
    !pattern.matches?(target("cellbound-3d-steamworks-win64-release"))
  end

  test "parse names the declared targets when the name starts with none of them" do
    When
    Dev::Lifecycle::TargetPattern.parse("opencell-win64", all_declarations)

    Then
    error = raises(Dev::Lifecycle::TargetPattern::UnknownTargetError)
    error.message.include?("'opencell-win64' names no declared target")
    error.message.include?("cellbound-3d, cellbound-3d-steamworks, cellbound-3d-server, rspock")
  end

  test "parse refuses an axis value the target does not declare — or any value, for a target without the axis: #{name}" do
    When
    Dev::Lifecycle::TargetPattern.parse(name, all_declarations)

    Then
    error = raises(error_class)
    error.message.include?(message)

    Where
    name                          | error_class | message
    "cellbound-3d-macos"          | Dev::Lifecycle::TargetPattern::UnsupportedPlatformError  | "does not declare platform 'macos' (declared: win64, linux64)"
    "rspock-win64"                | Dev::Lifecycle::TargetPattern::UnsupportedPlatformError  | "target 'rspock' declares no platforms"
    "cellbound-3d-steamworks-dev" | Dev::Lifecycle::TargetPattern::UnsupportedConfigError    | "does not declare config 'dev' (declared: release)"
    "rspock-release"              | Dev::Lifecycle::TargetPattern::UnsupportedConfigError    | "target 'rspock' declares no configs"
  end

  test "parse refuses anything after the config segment, stating the target's grammar: #{name}" do
    When
    Dev::Lifecycle::TargetPattern.parse(name, all_declarations)

    Then
    error = raises(Dev::Lifecycle::TargetPattern::TrailingSegmentError)
    error.message.include?("'#{trailing}' follows")
    error.message.include?(grammar)

    Where
    name                             | trailing      | grammar
    "cellbound-3d-win64-dev-steam"   | "steam"       | "cellbound-3d-<win64|linux64>-<dev|release>"
    "cellbound-3d-dev-win64"         | "win64"       | "cellbound-3d-<win64|linux64>-<dev|release>"
    "cellbound-3d-foo-bar"           | "foo-bar"     | "cellbound-3d-<win64|linux64>-<dev|release>"
    "rspock-gem"                     | "gem"         | "the grammar is rspock"
  end

  test "patterns are values" do
    Expect
    Dev::Lifecycle::TargetPattern.parse("cellbound-3d-win64", all_declarations) ==
      Dev::Lifecycle::TargetPattern.parse("cellbound-3d-win64", all_declarations)
    Dev::Lifecycle::TargetPattern.parse("cellbound-3d-win64", all_declarations).hash ==
      Dev::Lifecycle::TargetPattern.parse("cellbound-3d-win64", all_declarations).hash
    Dev::Lifecycle::TargetPattern.parse("cellbound-3d-win64", all_declarations) !=
      Dev::Lifecycle::TargetPattern.parse("cellbound-3d", all_declarations)
    Dev::Lifecycle::TargetPattern.parse("cellbound-3d-win64", all_declarations).to_s == "cellbound-3d-win64"
  end
end
