# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/runner_family/id"

transform!(RSpock::AST::Transformation)
class Dev::RunnerFamily::IdTest < Minitest::Test
  # --- parsing and spelling -------------------------------------------------

  test "parse reads #{text} as #{kind}: #{expected.inspect}, and spells it back the same" do
    When
    id = Dev::RunnerFamily::Id.parse(text)

    Then
    [id.scope, id.group, id.role, id.slot] == expected
    id.kind == kind
    id.to_s == text

    Where
    text                              | kind     | expected
    "d3mlabs"                         | "org"    | ["d3mlabs", nil, nil, nil]
    "d3mlabs:ai-flow"                 | "group"  | ["d3mlabs", "ai-flow", nil, nil]
    "d3mlabs:ai-flow:agent"           | "family" | ["d3mlabs", "ai-flow", "agent", nil]
    "d3mlabs:ai-flow:agent:2"         | "slot"   | ["d3mlabs", "ai-flow", "agent", 2]
    "d3mlabs:Default:build-host"      | "family" | ["d3mlabs", "Default", "build-host", nil]
    "d3mlabs:ue-hosted:build-host:12" | "slot"   | ["d3mlabs", "ue-hosted", "build-host", 12]
    "JPDuchesne/snappy"               | "repo"   | ["JPDuchesne/snappy", nil, nil, nil]
    "JPDuchesne/snappy:agent"         | "family" | ["JPDuchesne/snappy", nil, "agent", nil]
    "JPDuchesne/snappy:build-host:1"  | "slot"   | ["JPDuchesne/snappy", nil, "build-host", 1]
  end

  test "the scope's shape decides the segments: a repo scope's next segment is the role, an org's is the group" do
    Expect
    Dev::RunnerFamily::Id.parse("d3mlabs:agent").group == "agent"
    Dev::RunnerFamily::Id.parse("d3mlabs:agent").role.nil?
    Dev::RunnerFamily::Id.parse("d3mlabs/dev:agent").role == "agent"
    Dev::RunnerFamily::Id.parse("d3mlabs/dev:agent").group.nil?
  end

  test "parse refuses #{text.inspect}: #{why}" do
    When
    Dev::RunnerFamily::Id.parse(text)

    Then
    error = raises Dev::RunnerFamily::Id::MalformedIdError
    error.message.include?(mentions)

    Where
    text                             | why                                          | mentions
    ""                               | "nothing"                                    | "is not a family id"
    ":ai-flow"                       | "an empty scope"                             | "is not a family id"
    "d3mlabs::agent"                 | "an empty segment"                           | "is not a family id"
    "d3mlabs:ai-flow:agent:"         | "a trailing separator"                       | "is not a family id"
    "d3mlabs:ai-flow:agent:two"      | "an ordinal that is not an integer"          | "the segment after the role is the slot's ordinal"
    "d3mlabs:ai-flow:agent:0"        | "slot 0"                                     | "1 or more"
    "d3mlabs:ai-flow:agent:2:extra"  | "one level too many"                         | "one level too many"
    "JPDuchesne/snappy:agent:2:3"    | "one level too many at a repo"               | "one level too many"
    "d3mlabs/"                       | "a repo scope with no name"                  | "is not a family id's scope"
    "a/b/c"                          | "a repo scope with two slashes"              | "is not a family id's scope"
    "d3mlabs:ai flow:agent"          | "whitespace in a segment"                    | "cannot be a family id's group"
  end

  test "new refuses a repo-scoped id with a group, an org role without one, a slot without a role, and an ordinal under 1" do
    Expect
    assert_raises(Dev::RunnerFamily::Id::MalformedIdError) { Dev::RunnerFamily::Id.new(scope: "d3mlabs/dev", group: "ai-flow", role: "agent") }.is_a?(StandardError)
    assert_raises(Dev::RunnerFamily::Id::MalformedIdError) { Dev::RunnerFamily::Id.new(scope: "d3mlabs", role: "agent") }.is_a?(StandardError)
    assert_raises(Dev::RunnerFamily::Id::MalformedIdError) { Dev::RunnerFamily::Id.new(scope: "d3mlabs", group: "ai-flow", slot: 2) }.is_a?(StandardError)
    assert_raises(Dev::RunnerFamily::Id::MalformedIdError) { Dev::RunnerFamily::Id.new(scope: "d3mlabs", group: "ai-flow", role: "agent", slot: 0) }.is_a?(StandardError)
  end

  test "an id is a value: equal to another spelling the same segments, a hash key" do
    Given
    one = Dev::RunnerFamily::Id.parse("d3mlabs:ai-flow:agent:2")
    same = Dev::RunnerFamily::Id.new(scope: "d3mlabs", group: "ai-flow", role: "agent", slot: 2)
    other = Dev::RunnerFamily::Id.parse("d3mlabs:ai-flow:agent:3")

    Expect
    one == same
    one.hash == same.hash
    one != other
    { one => 1 }.key?(same)
  end

  # --- navigation -----------------------------------------------------------

  test "family, group_prefix, scope_prefix and at_slot walk the id's levels" do
    Given
    slot = Dev::RunnerFamily::Id.parse("d3mlabs:ai-flow:agent:2")
    lane = Dev::RunnerFamily::Id.parse("JPDuchesne/snappy:agent")

    Expect
    slot.family.to_s == "d3mlabs:ai-flow:agent"
    slot.family.family == slot.family
    slot.group_prefix.to_s == "d3mlabs:ai-flow"
    slot.scope_prefix.to_s == "d3mlabs"
    slot.family.at_slot(3).to_s == "d3mlabs:ai-flow:agent:3"
    slot.at_slot(3).to_s == "d3mlabs:ai-flow:agent:3"
    lane.group_prefix.nil?
    lane.at_slot(1).to_s == "JPDuchesne/snappy:agent:1"
    Dev::RunnerFamily::Id.parse("d3mlabs").group_prefix.nil?
  end

  test "family and at_slot refuse a prefix above the family" do
    Expect
    assert_raises(Dev::RunnerFamily::Id::MalformedIdError) { Dev::RunnerFamily::Id.parse("d3mlabs:ai-flow").family }.is_a?(StandardError)
    assert_raises(Dev::RunnerFamily::Id::MalformedIdError) { Dev::RunnerFamily::Id.parse("d3mlabs").at_slot(1) }.is_a?(StandardError)
  end

  test "prefixes lists every selector an id answers to, widest first — #{text}" do
    Expect
    Dev::RunnerFamily::Id.parse(text).prefixes.map(&:to_s) == expected

    Where
    text                             | expected
    "d3mlabs:ai-flow:agent:2"        | ["d3mlabs", "d3mlabs:ai-flow", "d3mlabs:ai-flow:agent", "d3mlabs:ai-flow:agent:2"]
    "d3mlabs:ai-flow:agent"          | ["d3mlabs", "d3mlabs:ai-flow", "d3mlabs:ai-flow:agent"]
    "d3mlabs:ai-flow"                | ["d3mlabs", "d3mlabs:ai-flow"]
    "d3mlabs"                        | ["d3mlabs"]
    "JPDuchesne/snappy:build-host:1" | ["JPDuchesne/snappy", "JPDuchesne/snappy:build-host", "JPDuchesne/snappy:build-host:1"]
  end

  test "predicates: #{text} is #{kind}" do
    Given
    id = Dev::RunnerFamily::Id.parse(text)

    Expect
    [id.org_scoped?, id.scope_prefix?, id.group_prefix?, id.family?, id.slot?] == flags
    id.org == org

    Where
    text                      | kind                    | flags                             | org
    "d3mlabs"                 | "an org prefix"         | [true, true, false, false, false] | "d3mlabs"
    "d3mlabs:ai-flow"         | "a group prefix"        | [true, false, true, false, false] | "d3mlabs"
    "d3mlabs:ai-flow:agent"   | "an org family"         | [true, false, false, true, false] | "d3mlabs"
    "d3mlabs:ai-flow:agent:2" | "an org slot"           | [true, false, false, false, true] | "d3mlabs"
    "JPDuchesne/snappy"       | "a repo prefix"         | [false, true, false, false, false] | "JPDuchesne"
    "JPDuchesne/snappy:agent" | "a repo family"         | [false, false, false, true, false] | "JPDuchesne"
  end

  # --- selection ------------------------------------------------------------

  test "covers? reads an id as a selector: #{selector} #{covers ? "covers" : "does not cover"} #{other}" do
    Expect
    Dev::RunnerFamily::Id.parse(selector).covers?(Dev::RunnerFamily::Id.parse(other)) == covers

    Where
    selector                        | other                           | covers
    "d3mlabs"                       | "d3mlabs:ai-flow:agent:2"       | true
    "D3MLABS"                       | "d3mlabs:ai-flow:agent:2"       | true
    "d3mlabs:ai-flow"               | "d3mlabs:ai-flow:agent:2"       | true
    "d3mlabs:ai-flow:agent"         | "d3mlabs:ai-flow:agent:2"       | true
    "d3mlabs:ai-flow:agent:2"       | "d3mlabs:ai-flow:agent:2"       | true
    "d3mlabs:ai-flow:agent:2"       | "d3mlabs:ai-flow:agent:3"       | false
    "d3mlabs:ai-flow:agent"         | "d3mlabs:ai-flow:orchestrator"  | false
    "d3mlabs:ai-flow"               | "d3mlabs:Default:build-host"    | false
    "d3mlabs:ai-flow:agent:2"       | "d3mlabs:ai-flow:agent"         | false
    "d3mlabs"                       | "d3mlabs/dev:agent"             | false
    "d3mlabs/dev"                   | "d3mlabs/dev:agent:1"           | true
    "d3mlabs/dev"                   | "d3mlabs/plans:agent:1"         | false
    "d3mlabs/dev:agent"             | "d3mlabs/dev:build-host"        | false
  end
end
