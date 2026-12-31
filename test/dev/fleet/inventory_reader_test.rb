# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/inventory_reader"
require "support/fake_gh"
require "support/fleet_fixtures"

# The fleet's inventory read off `<owner>/fleet`'s latest `runners`
# deploy (dev#1085): the one path asked, the three readings, and a
# record dev cannot read refusing rather than reading as no fleet.
transform!(RSpock::AST::Transformation)
class Dev::Fleet::InventoryReaderTest < Minitest::Test
  include FleetFixtures

  READER = Dev::Fleet::InventoryReader
  DEPLOYMENTS = "repos/acme/fleet/deployments?environment=runners&per_page=1"

  def setup
    @gh = FakeGh.new
  end

  def reader
    READER.new(gh: @gh)
  end

  # A forge deployment whose payload carries the facts.
  def deployment(facts)
    { "id" => 7, "ref" => "v2.4.0", "payload" => { "schema" => 1, "track" => "live", "builds" => [{ "build" => "fleet", "build_id" => "2.4.0+abc1234" }], "receipt" => facts } }
  end

  test "the latest runners deploy of <owner>/fleet carries the inventory: one api call, the fleet found as the owner's and nowhere else" do
    Given
    facts = { "fleet" => "acme/fleet", "generation" => "2.4.0", "pools" => agent_pools_fact(repos: ["acme/widgets"]) }
    @gh.answers(["api", DEPLOYMENTS], with: [deployment(facts)])

    When
    reading = reader.read("acme")

    Then
    reading.is_a?(READER::Deployed)
    reading.fleet == "acme/fleet"
    reading.inventory == Dev::Fleet::Inventory.from_facts(facts)
    @gh.paths == [DEPLOYMENTS]
  end

  test "an owner with no fleet repo the login can see reads as a repo in no fleet" do
    Given
    @gh.refuses(["api", DEPLOYMENTS], with: "gh: Not Found (HTTP 404)")

    When
    reading = reader.read("acme")

    Then
    reading.is_a?(READER::NoFleetRepo)
    reading.fleet == "acme/fleet"
  end

  test "a fleet repo #{state} reads as not deployed" do
    Given
    @gh.answers(["api", DEPLOYMENTS], with: deployments)

    When
    reading = reader.read("acme")

    Then
    reading.is_a?(READER::NotDeployed)
    reading.fleet == "acme/fleet"

    Where
    state | deployments
    "never deployed" | []
    "last deployed by a dev that recorded no pools" | [{ "id" => 7, "ref" => "v2.3.0", "payload" => { "schema" => 1, "track" => "live", "builds" => [], "receipt" => { "fleet" => "acme/fleet", "generation" => "2.3.0", "hosts" => {} } } }]
  end

  test "gh failing for any other reason is the api's error, not a missing fleet" do
    Given
    @gh.refuses(["api", DEPLOYMENTS], with: "gh: Bad credentials (HTTP 401)")

    When
    reader.read("acme")

    Then
    e = raises READER::ApiError
    e.message.include?("HTTP 401")
  end

  test "an answer or a record dev cannot read refuses, naming what is off: #{answer.inspect}" do
    Given
    @gh.answers(["api", DEPLOYMENTS], with: answer)

    When
    reader.read("acme")

    Then
    e = raises READER::MalformedRecordError
    e.message.include?(fragment)

    Where
    answer | fragment
    "not json" | "something other than JSON"
    { "id" => 7 } | "not a list"
    [3] | "listed Integer, not an object"
    [{ "id" => 7, "ref" => "v2.4.0", "payload" => "text" }] | "deployment payload is not an object"
    [{ "id" => 7, "ref" => "v2.4.0", "payload" => { "schema" => 1, "track" => "live", "builds" => [], "receipt" => { "fleet" => "acme/fleet", "generation" => "2.4.0", "pools" => { "acme:ai-flow:agent" => 1 } } } }] | "pool acme:ai-flow:agent is 1, expected a mapping"
  end
end
