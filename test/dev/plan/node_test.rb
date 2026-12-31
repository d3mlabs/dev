# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::NodeTest < Minitest::Test
  def node(number, title)
    Dev::Plan::Node.new(
      ref: Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: number), title: title,
      body: Dev::Plan::Body.parse("# #{title}\n", owner_repo: "d3mlabs/dev"),
    )
  end

  test "branch is ai/<n>-<slug>: #{label}" do
    Expect
    node(1075, title).branch == expected
    node(1075, title).branch_prefix == "ai/1075-"

    Where
    label                          | title                                                            | expected
    "a title slugified"            | "`dev plan build-node <plan> <node>`: one node's pass"           | "ai/1075-dev-plan-build-node-plan-node-one-node-s"
    "a short title"                | "Graph verb"                                                     | "ai/1075-graph-verb"
    "a cut that ends on a hyphen"  | "#{"a" * 39} b"                                                  | "ai/1075-#{"a" * 39}"
    "nothing to slug"              | "🎮" | "ai/1075-build"
  end

  test "author defaults to the ghost and updated_at to nil, for a store that carries neither" do
    Expect
    node(1, "T").author == ""
    node(1, "T").updated_at.nil?
  end

  test "with_body is the same node carrying the text given, parsed in its repo" do
    Given
    original = node(1, "T")

    When
    rewritten = original.with_body("# T\n\n## Problem / Opportunity\n\nWhy.\n")

    Then
    rewritten.body.goal == "Why."
    rewritten.ref == original.ref
    rewritten.title == original.title
    original.body.goal == ""
  end

  test "with_labels is the same node carrying the labels given — a store's readback onto it — the original untouched (dev#1281)" do
    Given
    original = node(1, "T")

    When
    relabelled = original.with_labels(["held", "ai"])

    Then
    relabelled.labels == ["held", "ai"]
    relabelled.held?
    [relabelled.ref, relabelled.title, relabelled.body] == [original.ref, original.title, original.body]
    original.labels == []
  end
end
