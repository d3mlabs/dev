# typed: false
# frozen_string_literal: true

require "stringio"
require "test_helper"
require "dev/plan"
require "support/fake_plan_actions"

# The dispatched executor over a fake GitHub Actions: what it asks the
# forge, how it finds the run it dispatched, what it reads back, and how
# it waits.
transform!(RSpock::AST::Transformation)
class Dev::Plan::ActionsExecutorTest < Minitest::Test
  Run = Dev::Plan::Run
  PLAN = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 104)
  NODE = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/x", number: 7)
  SUB_PLAN = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 105)
  # A leaf of SUB_PLAN, in the plans repo itself.
  OTHER_NODE = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 40)
  DRIVER_RUN = "https://github.com/d3mlabs/plans/actions/runs/1"
  DRIVER = Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost")
  REQUESTER = Dev::Plan::Requester.new(logins: ["JPDuchesne"])
  # A tick longer than any wait here that ends on a run moving: what the
  # wait is bounded by when the test is about the run, not the tick.
  TICK = 600

  def setup
    @actions = FakePlanActions.new(carrying: ["d3mlabs/x", "d3mlabs/plans"])
    @slept = []
    @now = 0.0
    @err = StringIO.new
  end

  def executor(actions = @actions, poll_interval: 15, queue_wait: 600)
    Dev::Plan::ActionsExecutor.new(
      workflow_runs: Dev::Lifecycle::WorkflowRuns.new(gh: actions.gh, sleeper: ->(_seconds) { nil }),
      runs: Dev::Plan::GithubRuns.new(executor: actions.command_line),
      err: @err, poll_interval: poll_interval, queue_wait: queue_wait,
      sleeper: ->(seconds) { sleep_for(seconds) }, clock: -> { @now },
    )
  end

  # The fake clock advances by each sleep.
  def sleep_for(seconds)
    @slept << seconds
    @now += seconds
  end

  def node_dispatch(id: "20261222T100000Z-aaaa", bases: ["ai/6-base"])
    Dev::Plan::Dispatch.new(
      plan: PLAN, node: NODE, bases: bases, requester: REQUESTER, driver: DRIVER, id: id, model: "acme-mini",
      driver_run: DRIVER_RUN, runner: "ai-build",
    )
  end

  # A sub-plan's leaf, dispatched for the sub-plan it is a node of (plans#139).
  def sub_plan_leaf_dispatch(id: "20261222T100000Z-bbbb")
    Dev::Plan::Dispatch.new(
      plan: SUB_PLAN, node: OTHER_NODE, requester: REQUESTER, driver: DRIVER, id: id, driver_run: DRIVER_RUN, runner: "ai-build",
    )
  end

  test "the default sleeper is Kernel.sleep and the default clock is monotonic seconds: the wait really waits outside tests" do
    When "the defaults every test here replaces are asked directly"
    Dev::Plan::ActionsExecutor::DEFAULT_SLEEPER.call(3)
    now = Dev::Plan::ActionsExecutor::DEFAULT_CLOCK.call

    Then
    1 * Kernel.sleep(3)
    now.is_a?(Float)
    now <= Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  test "dispatch runs the stub on the node repo's default branch with the dispatch's inputs, finds the run by its name and answers it queued" do
    When
    run = executor.dispatch(node_dispatch)

    Then "the node's runs are listed first (plans#139); the dispatch is a workflow run of the stub in the node's repo, no --ref, every input as -f"
    @actions.calls.first == ["gh", "api", "repos/d3mlabs/x/actions/workflows/dev-plan.yml/runs?event=workflow_dispatch&per_page=100"]
    @actions.calls.fetch(1) == [
      "workflow", "run", "dev-plan.yml", "-R", "d3mlabs/x",
      "-f", "plan=d3mlabs/plans#104", "-f", "node=d3mlabs/x#7", "-f", "bases=ai/6-base", "-f", "requester=JPDuchesne", "-f", "driver=d3mlabs-buildhost",
      "-f", "id=20261222T100000Z-aaaa", "-f", "model=acme-mini", "-f", "driver_run=#{DRIVER_RUN}", "-f", "runner=ai-build",
    ]
    @actions.calls.fetch(2).first(6) == ["run", "list", "--workflow", "dev-plan.yml", "-R", "d3mlabs/x"]
    # The run GitHub made is the one answered: queued, named by the scheme, grouped per node.
    listed = @actions.dispatched.fetch(0)
    listed.name == "plan build-node d3mlabs/plans#104 d3mlabs/x#7 20261222T100000Z-aaaa"
    listed.group == "plan-node-d3mlabs/x#7"
    run == Run.new(status: Run::Status::Queued, outcome: nil, url: listed.url)
    run.page?
  end

  test "a sub-plan's leaf is dispatched in the leaf's repo, for the sub-plan it is a node of, to the node pool: no dispatch is ever a driver's (plans#139)" do
    When
    run = executor.dispatch(sub_plan_leaf_dispatch)

    Then
    dispatched = @actions.calls.find { |argv| argv.first(2) == ["workflow", "run"] }
    dispatched.first(5) == ["workflow", "run", "dev-plan.yml", "-R", "d3mlabs/plans"]
    dispatched.include?("runner=ai-build")
    dispatched.include?("plan=d3mlabs/plans#105")
    dispatched.include?("node=d3mlabs/plans#40")
    @actions.dispatched.fetch(0).name == "plan build-node d3mlabs/plans#105 d3mlabs/plans#40 20261222T100000Z-bbbb"
    @actions.dispatched.fetch(0).group == "plan-node-d3mlabs/plans#40"
    run.status == Run::Status::Queued
  end

  test "the run is found once the listing shows it, the listing lagging the dispatch" do
    Given
    actions = FakePlanActions.new(carrying: ["d3mlabs/x"], listing_lag: 2)

    When
    run = executor(actions).dispatch(node_dispatch)

    Then
    run.status == Run::Status::Queued
    actions.calls.count { |argv| argv.first(2) == ["run", "list"] } == 3
  end

  test "a node whose run is in flight — observed through status — is not dispatched again: the run in flight is the answer" do
    Given "another driver's run of the node, in progress"
    other = @actions.dispatched_by_another(node_dispatch(id: "20261222T090000Z-ffff"))
    @actions.start(other)
    executor = executor()
    executor.status([NODE])

    When
    run = executor.dispatch(node_dispatch)

    Then
    run == Run.new(status: Run::Status::InProgress, outcome: nil, url: other.url)
    @actions.dispatched.size == 1
    @actions.calls.none? { |argv| argv.first(2) == ["workflow", "run"] }
  end

  test "a node whose run another relay started since this executor last looked is not dispatched again: dispatch lists the node's runs by name first, and the one in flight is the answer (plans#139) — #{what}" do
    Given "another relay's run of the node, never seen through status"
    other = @actions.dispatched_by_another(node_dispatch(id: "20261222T090000Z-ffff"))
    move.call(@actions, other)
    executor = executor()

    When
    run = executor.dispatch(node_dispatch)

    Then "the listing came first, nothing was started, and the run in flight is the node's"
    @actions.calls == [["gh", "api", "repos/d3mlabs/x/actions/workflows/dev-plan.yml/runs?event=workflow_dispatch&per_page=100"]]
    run == Run.new(status: expected_status, outcome: nil, url: other.url)
    @actions.dispatched == [other]
    executor.in_flight?

    Where
    what                    | move                                    | expected_status
    "still queued"          | ->(_actions, _run) { nil }              | Run::Status::Queued
    "picked up by a runner" | ->(actions, run) { actions.start(run) } | Run::Status::InProgress
  end

  test "a node whose last run ended is dispatched afresh: a completed run under the name is no run in flight" do
    Given
    ended = @actions.dispatched_by_another(node_dispatch(id: "20261222T090000Z-ffff"))
    @actions.finish(ended, "failure")

    When
    run = executor.dispatch(node_dispatch)

    Then
    @actions.dispatched.size == 2
    run == Run.new(status: Run::Status::Queued, outcome: nil, url: @actions.dispatched.fetch(1).url)
  end

  test "stop ends nothing — a dispatched run is GitHub's — and answers no node; the executor stops watching what it knew (dev#1161)" do
    Given "a run of this driver's in flight"
    executor = executor()
    executor.dispatch(node_dispatch)
    @actions.start(@actions.dispatched.fetch(0))
    before = executor.in_flight?

    When
    stopped = executor.stop

    Then "the run goes on, on GitHub; here nothing is in flight"
    before
    stopped == []
    !executor.in_flight?
    @actions.calls.none? { |argv| argv.first(2) == ["run", "cancel"] }
  end

  test "a restart in the dispatch window dispatches once more: the second run queues behind the first under the node's group, and status reads the first" do
    Given "a driver killed after its dispatch was accepted and before the run was listed; its successor asks GitHub, whose listing still lags at the dispatch's own look"
    actions = FakePlanActions.new(carrying: ["d3mlabs/x"], listing_lag: 2)
    first = actions.dispatched_by_another(node_dispatch(id: "20261222T090000Z-dead"))
    executor = executor(actions)
    before = executor.status([NODE])

    When "the successor derives the node ready and dispatches past the listing; GitHub runs the first, the second exits already underway — the group is the window's backstop"
    second_run = executor.dispatch(node_dispatch)
    second = actions.dispatched.fetch(1)
    actions.start(first)
    during = executor.status([NODE])
    actions.finish(second, "neutral")
    after = executor.status([NODE])

    Then
    before == {}
    second != first
    second.group == first.group
    second_run.url == second.url
    during.fetch(NODE) == Run.new(status: Run::Status::InProgress, outcome: nil, url: first.url)
    after.fetch(NODE) == Run.new(status: Run::Status::InProgress, outcome: nil, url: first.url)
  end

  test "status is each node's latest run as GitHub lists it, one listing per repo; a node never dispatched has none" do
    Given
    run = @actions.dispatched_by_another(node_dispatch)
    @actions.finish(run, "failure")

    When
    status = executor.status([NODE, OTHER_NODE])

    Then
    status == { NODE => Run.new(status: Run::Status::Completed, outcome: Run::Outcome::Failure, url: run.url) }
    @actions.calls == [
      ["gh", "api", "repos/d3mlabs/x/actions/workflows/dev-plan.yml/runs?event=workflow_dispatch&per_page=100"],
      ["gh", "api", "repos/d3mlabs/plans/actions/workflows/dev-plan.yml/runs?event=workflow_dispatch&per_page=100"],
    ]
  end

  test "runnable? is whether the repo carries the stub as this identity sees it, asked once per repo" do
    Given
    executor = executor()

    When
    carrying = executor.runnable?("d3mlabs/x")
    again = executor.runnable?("d3mlabs/x")
    without = executor.runnable?("d3mlabs/no-stub")

    Then
    carrying == true
    again == true
    without == false
    @actions.calls == [
      ["api", "repos/d3mlabs/x/actions/workflows/dev-plan.yml"],
      ["api", "repos/d3mlabs/no-stub/actions/workflows/dev-plan.yml"],
    ]
  end

  test "a dispatch to a repo without the stub is gh's refusal — the driver should have read runnable? first" do
    When
    executor.dispatch(Dev::Plan::Dispatch.new(
      plan: PLAN, node: Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/no-stub", number: 1), requester: REQUESTER, driver: DRIVER,
      id: "20261222T100000Z-cccc", runner: "ai-build",
    ))

    Then
    raises Dev::Lifecycle::Gh::CommandFailedError
  end

  test "a rework dispatch runs the stub like a build with `rework=true` as one more input, named and grouped as the node's run (dev#1339)" do
    Given
    rework = Dev::Plan::Dispatch.new(
      plan: PLAN, node: NODE, bases: [], requester: REQUESTER, driver: DRIVER, id: "20261222T100000Z-dddd", driver_run: DRIVER_RUN,
      runner: "ai-build", rework: true,
    )

    When
    run = executor.dispatch(rework)

    Then
    @actions.calls.fetch(1) == [
      "workflow", "run", "dev-plan.yml", "-R", "d3mlabs/x",
      "-f", "plan=d3mlabs/plans#104", "-f", "node=d3mlabs/x#7", "-f", "bases=", "-f", "requester=JPDuchesne", "-f", "driver=d3mlabs-buildhost",
      "-f", "id=20261222T100000Z-dddd", "-f", "model=", "-f", "driver_run=#{DRIVER_RUN}", "-f", "runner=ai-build", "-f", "rework=true",
    ]
    @actions.dispatched.fetch(0).name == "plan build-node d3mlabs/plans#104 d3mlabs/x#7 20261222T100000Z-dddd"
    @actions.dispatched.fetch(0).group == "plan-node-d3mlabs/x#7"
    run.status == Run::Status::Queued
  end

  test "wait returns at once with nothing in flight, and otherwise polls the runs in flight until one moves: #{what}" do
    Given
    executor = executor()
    run = executor.dispatch(node_dispatch)
    move.call(@actions, @actions.dispatched.fetch(0))

    When
    in_flight = executor.in_flight?
    executor.wait(timeout: TICK)
    after = executor.status([NODE]).fetch(NODE)
    executor.wait(timeout: TICK) if after.status == Run::Status::Completed

    Then
    in_flight == true
    run.status == Run::Status::Queued
    after == Run.new(status: expected_status, outcome: expected_outcome, url: run.url)
    @slept == [15]
    executor.in_flight? == (expected_status != Run::Status::Completed)

    Where
    what                    | move                                                | expected_status          | expected_outcome
    "picked up by a runner" | ->(actions, run) { actions.start(run) }             | Run::Status::InProgress  | nil
    "ended green"           | ->(actions, run) { actions.finish(run) }            | Run::Status::Completed   | Run::Outcome::Success
    "ended red"             | ->(actions, run) { actions.finish(run, "failure") } | Run::Status::Completed   | Run::Outcome::Failure
  end

  test "wait keeps polling while nothing moves, sleeping the interval between looks" do
    Given "the dispatch's own look and its locate are the first two listings; a runner picks the run up before the wait's third look"
    executor = executor(poll_interval: 10)
    executor.dispatch(node_dispatch)
    @actions.before_listing(5) { |actions| actions.start(actions.dispatched.fetch(0)) }

    When
    executor.wait(timeout: TICK)

    Then
    @slept == [10, 10, 10]
    executor.status([NODE]).fetch(NODE).status == Run::Status::InProgress
  end

  test "wait handed a `woken` sleeps each look in one-second slices, asking it after each, and returns within a slice of a yes — the forge asked no more often for it (dev#1281)" do
    Given "a dispatch nothing picks up; the wake answers yes at the fourth asking"
    executor = executor(poll_interval: 15)
    executor.dispatch(node_dispatch)
    askings = 0
    woken = lambda do
      askings += 1
      askings >= 4
    end

    When
    executor.wait(timeout: TICK, woken: woken)

    Then "three slices slept, the fourth asking ended the wait before the look's interval; the run as it was"
    @slept == [1, 1, 1]
    askings == 4
    @now == 3.0
    executor.in_flight?
    executor.status([NODE]).fetch(NODE).status == Run::Status::Queued
  end

  test "wait handed a `woken` that never says yes polls as without one, the interval in slices; one handed none sleeps each interval whole (dev#1281)" do
    Given "two executors over dispatches nothing picks up"
    sliced = executor(poll_interval: 3)
    sliced.dispatch(node_dispatch)
    whole_actions = FakePlanActions.new(carrying: ["d3mlabs/x", "d3mlabs/plans"])
    whole = executor(whole_actions, poll_interval: 3)
    whole.dispatch(node_dispatch)

    When
    sliced.wait(timeout: 6, woken: -> { false })
    sliced_slept = @slept.dup
    @slept.clear
    whole.wait(timeout: 6)

    Then
    sliced_slept == [1, 1, 1, 1, 1, 1]
    @slept == [3, 3]
  end

  test "wait returns when the tick is spent with nothing moved — #{what} — the run still in flight, so the driver re-derives what GitHub shows by hand (dev#1178)" do
    Given "a dispatch nothing picks up"
    executor = executor(poll_interval: 15)
    executor.dispatch(node_dispatch)

    When
    executor.wait(timeout: timeout)

    Then "the looks stopped at the tick; the run is as it was"
    @slept == slept
    @now == timeout.to_f
    executor.in_flight?
    executor.status([NODE]).fetch(NODE).status == Run::Status::Queued

    Where
    what                                            | timeout | slept
    "a tick of two intervals is two looks"          | 30      | [15, 15]
    "a tick between intervals cuts the last look"   | 20      | [15, 5]
    "a tick shorter than the interval is one look"  | 10      | [10]
  end

  test "a dispatch of this driver's queued past the queue wait is reported once, naming the label, the repo, the body's path and both causes — the pool's repos:, the group's workflows: — and the wait goes on" do
    Given
    executor = executor(poll_interval: 60, queue_wait: 120)
    executor.dispatch(node_dispatch)
    @actions.before_listing(6) { |actions| actions.start(actions.dispatched.fetch(0)) }

    When
    executor.wait(timeout: TICK)

    Then "the report came once, at the look past the wait, and the looks went on until the run moved"
    @slept == [60, 60, 60, 60]
    @err.string ==
      "no runner picked up `ai-build` for d3mlabs/x within 2 minutes — " \
        "ask the fleet owner whether d3mlabs/x is in the pool's `repos:` " \
        "and whether d3mlabs/dev/.github/workflows/dev-plan-body.yml is in the group's `workflows:`\n"
  end

  test "another driver's queued run is watched without the report: only this driver's dispatches name the pool" do
    Given
    other = @actions.dispatched_by_another(node_dispatch(id: "20261222T090000Z-ffff"))
    executor = executor(poll_interval: 60, queue_wait: 60)
    executor.status([NODE])
    @actions.before_listing(4) { |actions| actions.start(other) }

    When
    executor.wait(timeout: TICK)

    Then
    @slept == [60, 60, 60]
    @err.string == ""
  end
end
