# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/plan_pull_requests"

transform!(RSpock::AST::Transformation)
class Dev::Plan::NodeTest < Minitest::Test
  def node(number, title, pull_request: nil)
    Dev::Plan::Node.new(
      ref: Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: number), title: title,
      body: Dev::Plan::Body.parse("# #{title}\n", owner_repo: "d3mlabs/dev"), pull_request: pull_request,
    )
  end

  class << self
    # A Where cell is evaluated on the class: the PR of a pass of the node, open or merged.
    def pull_request(merged: false)
      PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/9", head: "ai/1-t", merged: merged)
    end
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

  # dev#1366: the one rule behind a PR's row on the board and its line in
  # the log — the PR exists and is not merged — whatever the node's state.
  test "open_pull_request is the node's PR while it is not merged — #{label}" do
    Expect
    [node(1, "T", pull_request: pr).open_pull_request] == [open ? pr : nil]

    Where
    label         | pr                         | open
    "no PR"       | nil                        | false
    "an open PR"  | pull_request               | true
    "a merged PR" | pull_request(merged: true) | false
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

  test "the `rework` label is the hand's ask (plans#128), and `marks` lists the marks the node carries in their order — #{label}" do
    Expect
    Dev::Plan::Node::REWORK_LABEL == "rework"
    node(1, "T").with_labels(labels).rework_requested? == asked
    node(1, "T").with_labels(labels).marks == marks

    Where
    label                      | labels                             | asked | marks
    "no label"                 | []                                 | false | []
    "labels that mark nothing" | ["ai", "manual"]                   | false | []
    "the ask alone"            | ["rework"]                         | true  | ["rework"]
    "every mark, out of order" | ["rework", "ai", "failed", "held"] | true  | ["held", "failed", "rework"]
  end
end
