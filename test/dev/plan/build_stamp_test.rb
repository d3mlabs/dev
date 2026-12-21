# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::BuildStampTest < Minitest::Test
  NODE = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: 1075)

  test "renders as one HTML comment carrying the node, the base, the model and the parent's synced_at, and parses back to itself" do
    Given
    stamp = Dev::Plan::BuildStamp.new(node: NODE, base: "abc1234", model: "acme-large-v2", parent_synced_at: "2026-12-19T09:15:02Z")

    Expect
    stamp.to_s == "<!-- dev:build-node d3mlabs/dev#1075 base:abc1234 model:acme-large-v2 parent-synced-at:2026-12-19T09:15:02Z -->"
    Dev::Plan::BuildStamp.parse("Implements it.\n\n#{stamp}\n") == stamp
  end

  test "a nil model (the agent's default) and a nil synced_at (no parent) are spelled `none` and read back as nil" do
    Given
    stamp = Dev::Plan::BuildStamp.new(node: NODE, base: "abc1234", model: nil, parent_synced_at: nil)

    Expect
    stamp.to_s == "<!-- dev:build-node d3mlabs/dev#1075 base:abc1234 model:none parent-synced-at:none -->"
    Dev::Plan::BuildStamp.parse(stamp.to_s) == stamp
    Dev::Plan::BuildStamp.parse(stamp.to_s).model.nil?
  end

  test "a body with no stamp raises MalformedStampError" do
    When
    Dev::Plan::BuildStamp.parse("<!-- ai-flow:build #7 base:abc -->")

    Then
    raises Dev::Plan::BuildStamp::MalformedStampError
  end
end
