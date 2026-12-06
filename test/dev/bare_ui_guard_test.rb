# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/bare_ui_guard"
require "dev/ui"
require "stringio"

transform!(RSpock::AST::Transformation)
class BareUiGuardTest < Minitest::Test
  test "the test harness arms the guard for every test process" do
    Expect "test_helper set the kill-switch, so a NoUi without a sink fails the test that built it instead of narrating to the terminal"
    ENV[Dev::BareUiGuard::ENV_VAR] == "1"
    Dev::BareUiGuard.forbidden? == true
  end

  test "check! raises SinkError naming the sink to pass, as an Exception the CLI boundary does not map to an exit" do
    When "a sinkless NoUi is built under the armed guard"
    error = assert_raises(Dev::BareUiGuard::SinkError) { Dev::BareUiGuard.check! }

    Then
    error.message.include?("NoUi with no sink")
    error.message.include?("RecordingUi.new")
    error.message.include?("NoUi.new(out: StringIO.new)")
    error.message.include?(Dev::BareUiGuard::ENV_VAR)
    !error.is_a?(StandardError)
  end

  test "check! is a no-op when the switch is #{label}: a user's dev narrates to its terminal" do
    Given "the switch #{label}"
    previous = allow_bare_ui
    ENV[Dev::BareUiGuard::ENV_VAR] = value unless value.nil?

    When "the gate is asked"
    refused = begin
      Dev::BareUiGuard.check!
      false
    rescue Dev::BareUiGuard::SinkError
      true
    end

    Then "nothing was raised"
    refused == false

    Cleanup
    restore_bare_ui_guard(previous)

    Where
    label   | value
    "unset" | nil
    "off"   | "0"
  end

  test "NoUi.new with no sink is the seam: refused under the armed guard, before it can narrate" do
    When "a bare NoUi is built"
    Dev::NoUi.new

    Then
    raises Dev::BareUiGuard::SinkError
  end

  test "NoUi.new over a sink is admitted under the armed guard" do
    Expect
    Dev::NoUi.new(out: StringIO.new).is_a?(Dev::NoUi)
  end

  test "NoUi.new with no sink is admitted with the guard lifted: the default sink is the user's terminal" do
    Given "the guard lifted for this test"
    previous = allow_bare_ui

    Expect
    Dev::NoUi.new.is_a?(Dev::NoUi)

    Cleanup
    restore_bare_ui_guard(previous)
  end
end
