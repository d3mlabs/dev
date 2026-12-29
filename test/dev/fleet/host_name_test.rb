# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/host_name"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::HostNameTest < Minitest::Test
  test "a GitHub label is a host's name: it spells as given, labels as host-<name>, and is equal by text — #{text}" do
    When
    name = Dev::Fleet::HostName.new(text)

    Then
    name.to_s == text
    name.label == "host-#{text}"
    name == Dev::Fleet::HostName.new(text)
    name != Dev::Fleet::HostName.new("other")

    Where
    text      | _
    "jpd-mbp" | nil
    "JPSFF"   | nil
    "mac1"    | nil
    "box.lan" | nil
    "a_b"     | nil
    "9"       | nil
  end

  test "#{text.inspect} is not a GitHub label, so not a host's name" do
    When
    Dev::Fleet::HostName.new(text)

    Then
    e = raises(Dev::Fleet::HostName::NotALabelError)
    e.message == "#{text.inspect} cannot be a host's name — a fleet's host name is a GitHub label: letters, digits, `-`, `_` and `.`"

    Where
    text      | _
    ""        | nil
    "a b"     | nil
    "-mac"    | nil
    "_box"    | nil
    ".hidden" | nil
    "jpd/mbp" | nil
    "héro"    | nil
    "box:1"   | nil
  end
end
