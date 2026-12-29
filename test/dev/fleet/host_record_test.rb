# typed: false
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "tmpdir"
require "dev/fleet/host_name"
require "dev/fleet/host_record"
require "dev/host_probe_guard"
require "support/host_probe_guard_helper"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::HostRecordTest < Minitest::Test
  include HostProbeGuardHelper

  RECORD = Dev::Fleet::HostRecord
  JOINED_AT = Time.utc(2026, 12, 28, 20, 15, 0)

  def setup
    @root = Dir.mktmpdir
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def record(fleet: "d3mlabs/fleet", name: "jpd-mbp", registration_id: 41, joined_at: JOINED_AT)
    RECORD.new(fleet: fleet, name: Dev::Fleet::HostName.new(name), registration_id: registration_id, joined_at: joined_at)
  end

  def store
    RECORD::Store.new(dir: File.join(@root, "fleets"))
  end

  test "a record round-trips through its JSON: the fleet, the name, the registration id, the time in UTC" do
    Given
    written = record(joined_at: Time.new(2026, 12, 28, 15, 15, 0, "-05:00"))

    When
    text = written.to_json

    Then
    text == <<~JSON
      {
        "fleet": "d3mlabs/fleet",
        "name": "jpd-mbp",
        "registration_id": 41,
        "joined_at": "2026-12-28T20:15:00Z"
      }
    JSON
    RECORD.parse(text) == record
    RECORD.parse(text) != record(registration_id: 42)
  end

  test "a file that is not a host record is refused naming what is wrong — #{what}" do
    When
    RECORD.parse(text)

    Then
    e = raises(RECORD::MalformedRecordError)
    e.message.start_with?("not a host record: ")
    e.message.include?(said)

    Where
    what                 | text                                                                                               | said
    "not JSON"           | "{"                                                                                                | "expected"
    "not a mapping"      | "[]"                                                                                               | "expected a mapping, got []"
    "no fleet"           | '{"name":"jpd-mbp","registration_id":41,"joined_at":"2026-12-28T20:15:00Z"}'                       | "`fleet` is nil, expected a string"
    "name not a label"   | '{"fleet":"d3mlabs/fleet","name":"a b","registration_id":41,"joined_at":"2026-12-28T20:15:00Z"}'   | "\"a b\" cannot be a host's name"
    "id not a number"    | '{"fleet":"d3mlabs/fleet","name":"jpd-mbp","registration_id":"x","joined_at":"2026-12-28T20:15:00Z"}' | "invalid value for Integer"
    "id missing"         | '{"fleet":"d3mlabs/fleet","name":"jpd-mbp","joined_at":"2026-12-28T20:15:00Z"}'                    | "can't convert nil into Integer"
    "time not ISO 8601"  | '{"fleet":"d3mlabs/fleet","name":"jpd-mbp","registration_id":41,"joined_at":"yesterday"}'          | "invalid xmlschema format"
  end

  test "the store keeps one file per fleet under the dir, named by the fleet with its slash spelled `--`, and reads it back" do
    Given
    records = store

    When
    records.write!(record)

    Then
    File.exist?(File.join(@root, "fleets", "d3mlabs--fleet.json"))
    records.read("d3mlabs/fleet") == record
    records.read("acme/fleet").nil?
    records.all == [record]
  end

  test "a host in two fleets keeps two records, listed by fleet; a re-join overwrites the fleet's" do
    Given
    records = store
    records.write!(record(fleet: "d3mlabs/fleet", registration_id: 1))
    records.write!(record(fleet: "acme/fleet", name: "mac-1"))

    When
    records.write!(record(fleet: "d3mlabs/fleet", registration_id: 2))

    Then
    records.all == [record(fleet: "acme/fleet", name: "mac-1"), record(fleet: "d3mlabs/fleet", registration_id: 2)]
  end

  test "the host's name: the fleet's record's when asked for a fleet; the one record's when it joined one fleet; nil otherwise — #{what}" do
    Given
    records = store
    fleets.each { |fleet, name| records.write!(record(fleet: fleet, name: name)) }

    Expect
    records.host_name(fleet: asked) == (expected && Dev::Fleet::HostName.new(expected))

    Where
    what                              | fleets                                                 | asked           | expected
    "no record"                       | {}                                                     | nil             | nil
    "no record, a fleet asked"        | {}                                                     | "d3mlabs/fleet" | nil
    "one fleet"                       | { "d3mlabs/fleet" => "jpd-mbp" }                       | nil             | "jpd-mbp"
    "one fleet, asked"                | { "d3mlabs/fleet" => "jpd-mbp" }                       | "d3mlabs/fleet" | "jpd-mbp"
    "one fleet, another asked"        | { "d3mlabs/fleet" => "jpd-mbp" }                       | "acme/fleet"    | nil
    "two fleets, none asked"          | { "d3mlabs/fleet" => "jpd-mbp", "acme/fleet" => "m1" } | nil             | nil
    "two fleets, one asked"           | { "d3mlabs/fleet" => "jpd-mbp", "acme/fleet" => "m1" } | "acme/fleet"    | "m1"
  end

  test "the default dir is the operator's dev config: $XDG_CONFIG_HOME/dev/fleets, ~/.config/dev/fleets without the variable" do
    Given
    xdg = ENV.fetch("XDG_CONFIG_HOME", nil)

    When
    ENV["XDG_CONFIG_HOME"] = "/tmp/xdg"
    with_xdg = RECORD::Store.default_dir
    ENV.delete("XDG_CONFIG_HOME")
    without_xdg = RECORD::Store.default_dir

    Then
    with_xdg == "/tmp/xdg/dev/fleets"
    without_xdg == File.join(Dir.home, ".config", "dev", "fleets")

    Cleanup
    xdg ? ENV["XDG_CONFIG_HOME"] = xdg : ENV.delete("XDG_CONFIG_HOME")
  end

  # The default dir is this machine's: a store built without one is the
  # composition root's, read at the first use — refused under the
  # harness naming `dir:`, and this machine's with the guard lifted.
  test "a store built over no dir reads this machine's at the first use, through the host-probe guard" do
    Given
    store = RECORD::Store.new
    xdg = ENV.fetch("XDG_CONFIG_HOME", nil)
    ENV["XDG_CONFIG_HOME"] = @root

    When
    guarded = begin
      store.all
    rescue Dev::HostProbeGuard::ProbedError => e
      e
    end
    guard = allow_host_probes
    RECORD::Store.new.write!(record)
    lifted = RECORD::Store.new.all

    Then
    guarded.is_a?(Dev::HostProbeGuard::ProbedError)
    guarded.message.include?("Fleet::HostRecord::Store.default_dir")
    guarded.message.include?("pass dir:")
    File.exist?(File.join(@root, "dev", "fleets", "d3mlabs--fleet.json"))
    lifted == [record]

    Cleanup
    restore_host_probe_guard(guard)
    xdg ? ENV["XDG_CONFIG_HOME"] = xdg : ENV.delete("XDG_CONFIG_HOME")
  end
end
