# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/host_name"
require "dev/fleet/management"
require "dev/runner_family/id"
require "dev/runner_role"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::ManagementTest < Minitest::Test
  test "a fleet's management slot is the family `<owner/fleet>:fleet`, one slot, labelled `fleet` and `host-<name>`, run as no confined identity" do
    Given
    management = Dev::Fleet::Management.new(fleet: "d3mlabs/fleet")
    host = Dev::Fleet::HostName.new("jpd-mbp")

    Expect
    management.fleet == "d3mlabs/fleet"
    management.id == Dev::RunnerFamily::Id.parse("d3mlabs/fleet:fleet")
    management.slot_id == Dev::RunnerFamily::Id.parse("d3mlabs/fleet:fleet:1")
    management.to_s == "d3mlabs/fleet:fleet"
    management.labels(host) == ["fleet", "host-jpd-mbp"]
    management.role(host).name == "fleet"
    management.role(host).labels == ["fleet", "host-jpd-mbp"]
    management.role(host).management? == true
    management.role(host).confinement == Dev::RunnerRole::Confinement::NONE
    management.role(host).group.nil?
    management.role(host).slot_base("jpd-mbp") == "jpd-mbp-fleet"
    management.join_command == "dev runner join d3mlabs/fleet"
  end

  test "two fleets' management slots are equal by fleet alone" do
    Expect
    Dev::Fleet::Management.new(fleet: "d3mlabs/fleet") == Dev::Fleet::Management.new(fleet: "d3mlabs/fleet")
    Dev::Fleet::Management.new(fleet: "d3mlabs/fleet") != Dev::Fleet::Management.new(fleet: "acme/fleet")
  end
end
