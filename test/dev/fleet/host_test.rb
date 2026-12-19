# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/host"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::HostTest < Minitest::Test
  test "a host's facts are spelled as the pools file and the plan spell them; a host declaring none has none" do
    Expect
    Dev::Fleet::Host.new(name: "JPSFF", wsl_memory_gib: 48).facts == { "wsl_memory" => "48GB" }
    Dev::Fleet::Host.new(name: "mac1").facts == {}
    Dev::Fleet::Host.new(name: "mac1") == Dev::Fleet::Host.new(name: "mac1")
    Dev::Fleet::Host.new(name: "mac1") != Dev::Fleet::Host.new(name: "mac1", wsl_memory_gib: 8)
  end

  test "#{name.inspect} with #{memory.inspect} GiB is refused: #{said}" do
    When
    Dev::Fleet::Host.new(name: name, wsl_memory_gib: memory)

    Then
    e = raises(Dev::Fleet::Host::InvalidHostError)
    e.message == said

    Where
    name    | memory | said
    ""      | nil    | "\"\" cannot be a host's name (empty, or holding whitespace)"
    "a b"   | nil    | "\"a b\" cannot be a host's name (empty, or holding whitespace)"
    "JPSFF" | 0      | "host JPSFF: `wsl_memory:` is 0 GiB — a VM has at least one"
  end
end
