# typed: false
# frozen_string_literal: true

require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"

# A project's `plan:` block (dev#1338): the rework cap its drivers obey.
transform!(RSpock::AST::Transformation)
class Dev::Plan::ProjectPolicyTest < Minitest::Test
  Policy = Dev::Plan::ProjectPolicy

  test "a checkout #{label} has the policy with #{cap} rework passes" do
    Given
    root = Pathname(Dir.mktmpdir)
    (root / "dev.yml").write(dev_yml) unless dev_yml.nil?

    When
    policy = Policy.load(root)

    Then
    policy == Policy.new(rework_cap: cap)
    policy.rework_cap == cap

    Cleanup
    FileUtils.rm_rf(root)

    Where
    label                          | dev_yml                                   | cap
    "without a dev.yml"            | nil                                       | 3
    "whose dev.yml is empty"       | ""                                        | 3
    "without a `plan:` block"      | "name: x\ncommands: {}\n"                 | 3
    "with an empty `plan:` block"  | "name: x\nplan:\n"                        | 3
    "saying `plan: rework: 5`"     | "name: x\nplan:\n  rework: 5\n"           | 5
    "saying `plan: rework: 1`"     | "name: x\nplan:\n  rework: 1\n"           | 1
  end

  test "parse refuses a block that is not a policy: #{label}" do
    When
    error = assert_raises(Policy::MalformedPolicyError) { Policy.parse(raw) }

    Then
    error.message.include?(says)

    Where
    label                  | raw                       | says
    "a scalar"             | 3                         | "`plan:` is a mapping"
    "a list"               | [{ "rework" => 3 }]       | "`plan:` is a mapping"
    "an unknown key"       | { "reworks" => 3 }        | "has no key \"reworks\" — only `rework:`"
    "a cap of none"        | { "rework" => 0 }         | "is a count of passes, one or more, not 0"
    "a negative cap"       | { "rework" => -1 }        | "is a count of passes, one or more, not -1"
    "a cap as a word"      | { "rework" => "three" }   | "is a count of passes, one or more, not \"three\""
    "a cap as a fraction"  | { "rework" => 2.5 }       | "is a count of passes, one or more, not 2.5"
  end

  test "the default policy is the three-pass one, and a policy is a value" do
    Expect
    Policy::DEFAULT == Policy.new(rework_cap: 3)
    Policy.parse(nil).equal?(Policy::DEFAULT)
    assert_value_semantics(Policy.new(rework_cap: 2), equal_to: Policy.new(rework_cap: 2), unequal_to: [Policy.new(rework_cap: 3)])
  end
end
