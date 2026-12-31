# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# One dispatch of the plan workflow — always a leaf's (plans#139): the
# inputs the driver sends and the name and group the stub derives from
# them — the same scheme, so the driver finds the run it dispatched and
# two drivers meet at GitHub.
transform!(RSpock::AST::Transformation)
class Dev::Plan::DispatchTest < Minitest::Test
  PLAN = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 104)
  NODE = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: 1078)
  DRIVER = Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost")

  def node_dispatch(**overrides)
    Dev::Plan::Dispatch.new(
      **{
        plan: PLAN, node: NODE, bases: ["d3mlabs/dev#1110", "d3mlabs/dev#1111"], requester: Dev::Plan::Requester.new(logins: ["JPDuchesne", "pat"]), driver: DRIVER,
        id: "20261219T091502Z-7f3a1b", model: "gpt-6.2", driver_run: "https://github.com/d3mlabs/plans/actions/runs/1", runner: "ai-build"
      }.merge(overrides),
    )
  end

  test "a dispatch is named `plan build-node <plan> <node> <id>` and grouped per node" do
    Given
    dispatch = node_dispatch

    Expect
    dispatch.run_name == "plan build-node d3mlabs/plans#104 d3mlabs/dev#1078 20261219T091502Z-7f3a1b"
    dispatch.concurrency_group == "plan-node-d3mlabs/dev#1078"
  end

  test "a dispatch without a node cannot be built: every dispatch is a leaf's, since a sub-plan is derived and never started (plans#139)" do
    When
    error = assert_raises(TypeError) { node_dispatch(node: nil) }

    Then
    error.message.include?("Can't set Dev::Plan::Dispatch.node to nil")
  end

  test "the inputs are every key the stub declares but `rework`, in its order, refs as `owner/repo#n`, bases and the requester's logins joined by a comma (dev#1298), the driver as its login beside the requester (plans#139), the optional ones empty when unset" do
    Expect
    node_dispatch.inputs == {
      "plan" => "d3mlabs/plans#104",
      "node" => "d3mlabs/dev#1078",
      "bases" => "d3mlabs/dev#1110,d3mlabs/dev#1111",
      "requester" => "JPDuchesne,pat",
      "driver" => "d3mlabs-buildhost",
      "id" => "20261219T091502Z-7f3a1b",
      "model" => "gpt-6.2",
      "driver_run" => "https://github.com/d3mlabs/plans/actions/runs/1",
      "runner" => "ai-build",
    }
    node_dispatch(bases: [], model: nil, driver_run: nil).inputs.values_at("bases", "model", "driver_run") == ["", "", ""]
    node_dispatch.inputs.keys == Dev::Plan::DispatchWorkflow::INPUTS - [Dev::Plan::DispatchWorkflow::REWORK_INPUT]
  end

  test "a dispatch is no rework unless said; `rework` rides the inputs as `true` only when set (dev#1339), so a build dispatch reaches a stub from before the input" do
    Given
    rework = node_dispatch(rework: true)

    Expect
    node_dispatch.rework == false
    !node_dispatch.inputs.key?("rework")
    rework.rework == true
    rework.inputs.keys == Dev::Plan::DispatchWorkflow::INPUTS
    rework.inputs.fetch("rework") == "true"
    rework.run_name == node_dispatch.run_name
    rework.concurrency_group == node_dispatch.concurrency_group
  end

  test "mint_id is `<utc instant>-<nonce>`, and two minted in one second differ by their nonce" do
    Given
    at = Time.utc(2026, 12, 19, 9, 15, 2)

    Expect
    Dev::Plan::Dispatch.mint_id(now: at, nonce: "7f3a") == "20261219T091502Z-7f3a"
    Dev::Plan::Dispatch.mint_id(now: at) != Dev::Plan::Dispatch.mint_id(now: at)
    Dev::Plan::Dispatch.mint_id.match?(/\A\d{8}T\d{6}Z-\h{4}\z/)
  end

  test "subject_of reads the node a run is for back off its name" do
    Expect
    Dev::Plan::Dispatch.subject_of(node_dispatch.run_name) == NODE
  end

  test "subject_of is nil for #{label}" do
    Expect
    Dev::Plan::Dispatch.subject_of(run_name).nil?

    Where
    label                                              | run_name
    "a run of another shape"                           | "Deploy"
    "a node's run with no id"                          | "plan build-node d3mlabs/plans#104 d3mlabs/dev#1078"
    "a sub-plan driver's run from before plans#139"    | "plan build d3mlabs/plans#104 20261219T091502Z-7f3a1b"
    "a bare ref the stub never writes"                 | "plan build-node d3mlabs/plans#104 #1078 20261219T091502Z-7f3a1b"
  end
end
