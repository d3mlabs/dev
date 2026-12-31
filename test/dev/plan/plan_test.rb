# typed: false
# frozen_string_literal: true

require "pathname"
require "test_helper"
require "dev/plan"
require "support/fake_plan_store"
require "support/plan_pull_requests"

transform!(RSpock::AST::Transformation)
class Dev::Plan::PlanTest < Minitest::Test
  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/plans")
  end

  def split_plan
    FakePlanStore.new
      .add("plans#1", title: "Plan")
      .add("dev#1", title: "Base", parent: "plans#1")
      .add("dev#2", title: "Mid", parent: "plans#1", blocked_by: ["dev#1", "ai-flow#7"])
      .add("dev#3", title: "Top", parent: "plans#1", blocked_by: ["dev#2"])
      .add("dev#4", title: "Aside", parent: "plans#1", labels: ["manual", "held"])
      .fetch(ref("plans#1"))
  end

  test "a plan knows its nodes, edges, external blockers and sinks" do
    Given
    plan = split_plan

    Expect
    plan.ref == ref("plans#1")
    !plan.leaf?
    plan.nodes.map(&:title) == ["Base", "Mid", "Top", "Aside"]
    plan.include?(ref("dev#2"))
    !plan.include?(ref("ai-flow#7"))
    plan.node(ref("dev#2")).title == "Mid"
    plan.edges == [
      Dev::Plan::Edge.new(from: ref("dev#2"), to: ref("dev#1")),
      Dev::Plan::Edge.new(from: ref("dev#2"), to: ref("ai-flow#7")),
      Dev::Plan::Edge.new(from: ref("dev#3"), to: ref("dev#2")),
    ]
    plan.external_blockers == [ref("ai-flow#7")]
    plan.sinks.map(&:title) == ["Top", "Aside"]
  end

  test "asking for a ref that is not a node is the typed error" do
    Expect
    error = assert_raises(Dev::Plan::Plan::UnknownNodeError) { split_plan.node(ref("dev#99")) }
    error.message == "d3mlabs/plans#1 has no node d3mlabs/dev#99"
  end

  test "a node reads its labels, openness and sub-plan-ness from the facts the store gave it" do
    Given
    plan = split_plan
    aside = plan.node(ref("dev#4"))

    Expect
    aside.manual?
    aside.held?
    aside.open?
    !aside.plan?
    !aside.templated?
    aside.repo == "d3mlabs/dev"
    aside.parent == ref("plans#1")
    plan.root.plan?
    plan.root.sub_issue_count == 4
    plan.root.edges == []
  end

  test "with_node is the plan with one node replaced in place — the root when it is the root — and the plan itself for a node of another plan (dev#1281)" do
    Given
    plan = split_plan
    held_base = plan.node(ref("dev#1")).with_labels(["held"])
    renamed_root = plan.root.with_labels(["ai"])

    When
    with_base = plan.with_node(held_base)
    with_root = plan.with_node(renamed_root)
    unchanged = plan.with_node(FakePlanStore.new.add("dev#99", title: "Elsewhere").fetch(ref("dev#99")).root)

    Then
    with_base.nodes.map(&:title) == ["Base", "Mid", "Top", "Aside"]
    with_base.node(ref("dev#1")).held?
    !plan.node(ref("dev#1")).held?
    with_root.root.labels == ["ai"]
    with_root.nodes == plan.nodes
    unchanged.equal?(plan)
  end

  test "a leaf fetched alone is a plan of no nodes" do
    Given
    plan = FakePlanStore.new.add("dev#1", title: "Leaf").fetch(ref("dev#1"))

    Expect
    plan.leaf?
    plan.sinks == []
    plan.external_blockers == []
  end

  test "PullRequest, Closure and Run are the values the store and executor hand over" do
    Given
    pr = PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/1", head: "ai/1-x", merged: true)
    run = Dev::Plan::Run.new(status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Busy, url: "u")

    Expect
    pr.merged?
    pr == PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/1", head: "ai/1-x", merged: true)
    pr != PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/1", head: "ai/1-x", merged: true,
      checks: Dev::Plan::PullRequest::Checks::Pending)
    Dev::Plan::Closure.deserialize("not_planned") == Dev::Plan::Closure::NotPlanned
    run.outcome == Dev::Plan::Run::Outcome::Busy
    run.url == "u"
    run.worktree.nil?
    run == Dev::Plan::Run.new(status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Busy, url: "u")
    run != Dev::Plan::Run.new(status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Busy, url: "u", worktree: Pathname("/w"))
  end
end
