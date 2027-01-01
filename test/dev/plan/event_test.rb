# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::EventTest < Minitest::Test
  include ValueSemanticsAssertions

  Event = Dev::Plan::Event
  Outcome = Dev::Plan::Run::Outcome

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/plans")
  end

  test "the set is sealed: two kinds of event, eleven of the store's marks, three of the executor's, and the synthetic Reconcile" do
    Expect
    Event.sealed_subclasses.to_set == Set[Event::NodeEvent, Event::Reconcile]
    Event::NodeEvent.sealed_subclasses.map(&:name).sort == %w[
      Dev::Plan::Event::Assigned Dev::Plan::Event::BodyEdited Dev::Plan::Event::EdgeChanged Dev::Plan::Event::ExecutorEvent
      Dev::Plan::Event::HoldLifted Dev::Plan::Event::HoldSet Dev::Plan::Event::NodeClosed Dev::Plan::Event::NodeReopened
      Dev::Plan::Event::PullRequestMerged Dev::Plan::Event::PullRequestOpened Dev::Plan::Event::SubIssueChanged Dev::Plan::Event::Unassigned
    ]
    Event::ExecutorEvent.sealed_subclasses.to_set == Set[Event::RunQueued, Event::RunStarted, Event::RunFinished]
    assert_raises(RuntimeError) { Event.new }.message.include?("abstract")
    assert_raises(RuntimeError) { Event::NodeEvent.new(node_ref: ref("dev#1")) }.message.include?("abstract")
  end

  test "an event of a node carries the ref and is a value of it: the same ref is the same event, another ref or another kind is not" do
    Given
    closed = Event::NodeClosed.new(node_ref: ref("dev#10"))

    Expect
    closed.node_ref == ref("dev#10")
    assert_value_semantics(
      closed,
      equal_to: Event::NodeClosed.new(node_ref: ref("d3mlabs/dev#10")),
      unequal_to: [Event::NodeClosed.new(node_ref: ref("dev#11")), Event::NodeReopened.new(node_ref: ref("dev#10"))],
    )
  end

  test "an executor's event carries the dispatch id beside the ref, and a finished run its conclusion" do
    Given
    finished = Event::RunFinished.new(node_ref: ref("dev#10"), dispatch_id: "20261221T120000Z-abcd", conclusion: Outcome::Success)

    Expect
    finished.dispatch_id == "20261221T120000Z-abcd"
    finished.conclusion == Outcome::Success
    assert_value_semantics(
      finished,
      equal_to: Event::RunFinished.new(node_ref: ref("dev#10"), dispatch_id: "20261221T120000Z-abcd", conclusion: Outcome::Success),
      unequal_to: [
        Event::RunFinished.new(node_ref: ref("dev#10"), dispatch_id: "20261221T120000Z-abcd", conclusion: Outcome::Failure),
        Event::RunFinished.new(node_ref: ref("dev#10"), dispatch_id: "20261221T120000Z-ffff", conclusion: Outcome::Success),
        Event::RunStarted.new(node_ref: ref("dev#10"), dispatch_id: "20261221T120000Z-abcd"),
      ],
    )
    assert_value_semantics(
      Event::RunQueued.new(node_ref: ref("dev#10"), dispatch_id: "a"),
      equal_to: Event::RunQueued.new(node_ref: ref("dev#10"), dispatch_id: "a"),
      unequal_to: [Event::RunQueued.new(node_ref: ref("dev#10"), dispatch_id: "b")],
    )
  end

  test "a Reconcile names the repo whose plans it covers" do
    Expect
    Event::Reconcile.new(owner_repo: "d3mlabs/plans").owner_repo == "d3mlabs/plans"
    assert_value_semantics(
      Event::Reconcile.new(owner_repo: "d3mlabs/plans"),
      equal_to: Event::Reconcile.new(owner_repo: "d3mlabs/plans"),
      unequal_to: [Event::Reconcile.new(owner_repo: "d3mlabs/dev")],
    )
  end
end
