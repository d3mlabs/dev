# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# The fork-point marker ai-flow's `/build` reads a PR's rebases from.
transform!(RSpock::AST::Transformation)
class Dev::Plan::ForkPointMarkerTest < Minitest::Test
  NODE = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: 1075)

  test "the marker is ai-flow's: the node's number and the commit the branch was cut from" do
    Expect
    Dev::Plan::ForkPointMarker.new(node: NODE, base: "abc1234").to_s == "<!-- ai-flow:build #1075 base:abc1234 -->"
  end

  test "a stamp's marker records the stamp's node and base" do
    Given
    stamp = Dev::Plan::BuildStamp.new(node: NODE, base: "abc1234", model: nil, parent_synced_at: nil)

    Expect
    Dev::Plan::ForkPointMarker.of(stamp) == Dev::Plan::ForkPointMarker.new(node: NODE, base: "abc1234")
  end
end
