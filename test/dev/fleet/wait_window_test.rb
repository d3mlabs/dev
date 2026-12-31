# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/wait_window"

# How long a fleet deploy watches its hosts' runs: `--wait 5m`, `2h`,
# `90s`, five minutes unless said.
transform!(RSpock::AST::Transformation)
class Dev::Fleet::WaitWindowTest < Minitest::Test
  WINDOW = Dev::Fleet::WaitWindow

  test "#{text.inspect} is #{seconds} seconds and spells itself #{spelled.inspect}" do
    Expect
    WINDOW.parse(text).seconds == seconds
    WINDOW.parse(text).to_s == spelled

    Where
    text   | seconds | spelled
    "5m"   | 300     | "5m"
    "2h"   | 7200    | "2h"
    "90s"  | 90      | "90s"
    "120s" | 120     | "2m"
    " 1h " | 3600    | "1h"
  end

  test "the default is five minutes, and windows compare by their span" do
    Expect
    WINDOW.default == WINDOW.parse("300s")
    WINDOW.default.hash == WINDOW.new(300).hash
    WINDOW::DEFAULT_SPELLING == "5m"
    WINDOW.parse("5m") != WINDOW.parse("2h")
  end

  test "#{text.inspect} is not a wait: MalformedWaitError" do
    When
    WINDOW.parse(text)

    Then
    raises WINDOW::MalformedWaitError

    Where
    text           | _
    ""             | nil
    "5"            | nil
    "m"            | nil
    "5 m"          | nil
    "5d"           | nil
    "-5m"          | nil
    "0m"           | nil
    "five minutes" | nil
  end

  test "a span of no seconds is refused too" do
    When
    WINDOW.new(0)

    Then
    raises WINDOW::MalformedWaitError
  end
end
