# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# What a plan edit reaches among its nodes (dev#1079): the anchors whose
# section changed between the synced body and the one being pushed, and
# the open nodes linking one of them — TL;DR and Key decisions counted
# for every node, since the brief hands them to each.
transform!(RSpock::AST::Transformation)
class Dev::Plan::DriftTest < Minitest::Test
  PLAN = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 106)

  SYNCED = <<~MARKDOWN
    # Graph verb

    ## Tech design

    ### TL;DR

    One paragraph of the whole.

    ### Key decisions

    #### Decision: one store

    **Recommendation: one.**

    ### Rollout

    Merge.

    ## Open questions

    None.
  MARKDOWN

  def body(text, owner_repo: PLAN.owner_repo)
    Dev::Plan::Body.parse(text, owner_repo: owner_repo)
  end

  def drift(after, before: SYNCED)
    Dev::Plan::Drift.new(before: body(before), after: body(after))
  end

  # A node of the plan whose Background links the given parent anchors.
  def node(number, links: [], closure: nil)
    background = links.map { |anchor| "- https://github.com/d3mlabs/plans/issues/106##{anchor}" }.join("\n")
    Dev::Plan::Node.new(
      ref: Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: number),
      title: "Node #{number}",
      body: body("# Node #{number}\n\n## Background\n\n#{background}\n", owner_repo: "d3mlabs/dev"),
      closure: closure,
      parent: PLAN,
    )
  end

  def plan(*nodes)
    Dev::Plan::Plan.new(root: Dev::Plan::Node.new(ref: PLAN, title: "Graph verb", body: body(SYNCED)), nodes: nodes)
  end

  test "changed_anchors names the sections that differ, an edited decision counting for it and for every section above it" do
    Expect
    drift(SYNCED.sub("**Recommendation: one.**", "**Recommendation: two.**")).changed_anchors == ["tech-design", "key-decisions", "decision-one-store"]
    drift(SYNCED.sub("Merge.", "Merge, then flip the label.")).changed_anchors == ["tech-design", "rollout"]
    drift(SYNCED).changed_anchors == []
  end

  test "a section removed or added is drift too, the addition reaching no node yet" do
    Expect
    drift(SYNCED.sub("## Open questions\n\nNone.\n", "")).changed_anchors == ["open-questions"]
    drift("#{SYNCED}\n## Risks\n\nFew.\n").changed_anchors == ["risks"]
    drift("#{SYNCED}\n## Risks\n\nFew.\n").affected(plan(node(1, links: ["rollout"]))) == []
  end

  test "affected lists the open nodes linking a changed anchor, with the anchors each links" do
    Given "1 links the decision, 2 the rollout, 3 nothing, 4 is closed"
    the_plan = plan(
      node(1, links: ["decision-one-store"]),
      node(2, links: ["rollout"]),
      node(3),
      node(4, links: ["decision-one-store"], closure: Dev::Plan::Closure::Completed),
    )

    When "the decision is edited"
    affected = drift(SYNCED.sub("**Recommendation: one.**", "**Recommendation: two.**")).affected(the_plan)

    Then "every open node is reached through Key decisions, node 1 through its own link too; the closed one is history"
    affected.map { |each| each.node.ref.number } == [1, 2, 3]
    affected.map(&:anchors) == [["key-decisions", "decision-one-store"], ["key-decisions"], ["key-decisions"]]
  end

  test "an edit to a section no node links reaches nothing" do
    Expect
    drift(SYNCED.sub("None.", "One.")).affected(plan(node(1, links: ["rollout"]), node(2))) == []
  end

  test "the TL;DR is every node's, linked or not" do
    Expect
    drift(SYNCED.sub("One paragraph", "Two paragraphs")).affected(plan(node(1), node(2, links: ["rollout"]))).map(&:anchors) == [["tldr"], ["tldr"]]
  end
end
