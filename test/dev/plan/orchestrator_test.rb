# typed: false
# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/fake_label_store"
require "support/fake_plan_issues"
require "support/fake_plan_store"
require "support/fake_plan_executor"
require "support/plan_pull_requests"

# The driver against the port alone: every test here holds for any
# `Plan::Executor`, so dev#1106's dispatched adapter runs them unchanged.
transform!(RSpock::AST::Transformation)
class Dev::Plan::OrchestratorTest < Minitest::Test
  State = Dev::Plan::State
  Run = Dev::Plan::Run
  Event = Dev::Plan::Event
  PLANS = "d3mlabs/plans"

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: PLANS)
  end

  def refs(*texts)
    texts.map { |text| ref(text) }
  end

  def pr(head, merged: false, **standing)
    PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/#{head.hash.abs % 1000}", head: head, merged: merged, **standing)
  end

  OPEN_PR = PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/10", head: "ai/10-x")

  def run_of(status, outcome = nil)
    Run.new(status: status, outcome: outcome, url: "https://github.com/d3mlabs/dev/actions/runs/1")
  end

  # The identity every driver here drives as, and — as each root's
  # assignee — the driver every node inherits (plans#139, dev#1295).
  DRIVER = Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost")
  DRIVEN = [DRIVER.login].freeze
  Requester = Dev::Plan::Requester

  # A plan of two nodes in one repo, the second waiting on the first.
  def linear_store
    FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: DRIVEN)
      .add("dev#10", title: "Base", parent: "plans#1")
      .add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"])
  end

  # The linear plan with its base held: a first pass that starts nothing
  # with nothing in flight — a lull (dev#1232).
  def held_base_store
    FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: DRIVEN)
      .add("dev#10", title: "Base", parent: "plans#1", labels: ["held"])
      .add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"])
  end

  # Two sub-plans under one: 95's node 253 waits on its sibling 231 and on
  # 252, a node of 105 — the cross-plan edge. The driver is plans#106's
  # assignee, inherited by every node under it; a build of a leaf loads
  # the leaf's own plan and not the plan above it (as the hold is read),
  # so a leaf-rooted test assigns the sub-plans too (dev#1295).
  def org_store(sub_plans_assigned: false)
    sub_plan_assignees = sub_plans_assigned ? DRIVEN : []
    FakePlanStore.new
      .add("plans#106", title: "Plan the driver", assignees: DRIVEN)
      .add("plans#95", title: "Carve ai-flow", parent: "plans#106", assignees: sub_plan_assignees)
      .add("plans#105", title: "The executor", parent: "plans#106", assignees: sub_plan_assignees)
      .add("ai-flow#231", title: "Build node", parent: "plans#95")
      .add("ai-flow#253", title: "Drive", parent: "plans#95", blocked_by: ["ai-flow#231", "ai-flow#252"])
      .add("ai-flow#252", title: "Executor port", parent: "plans#105")
  end

  # 105's node 252 waits on a whole sub-plan, 104, with a node of its own.
  def sub_plan_blocker_store(held: false)
    FakePlanStore.new
      .add("plans#106", title: "Plan the driver", assignees: DRIVEN)
      .add("plans#104", title: "The model", parent: "plans#106", labels: held ? ["held"] : [])
      .add("plans#105", title: "The executor", parent: "plans#106")
      .add("dev#40", title: "Model A", parent: "plans#104")
      .add("ai-flow#252", title: "Executor port", parent: "plans#105", blocked_by: ["plans#104"])
  end

  # The tick a test that is not about the tick watches by.
  TICK = 30

  # The orchestrator over the store and executor, every event kept; the
  # issues port a test that is not about the `rework` label leaves to a
  # fresh fake. Returns [orchestrator, events].
  def build(store, executor, issues: FakePlanIssues.new, **options)
    events = []
    orchestrator = Dev::Plan::Orchestrator.new(
      graph_reader: Dev::Plan::GraphReader.new(store: store),
      executor: executor,
      issues: issues,
      listener: ->(event) { events << event },
      driver: DRIVER,
      runner: "local",
      **{ watch_tick: TICK }.merge(options),
    )
    [orchestrator, events]
  end

  def states_of(events)
    events.select { |event| event.kind == "state" }.to_h { |event| [event.fields.fetch("ref"), event.fields.fetch("state")] }
  end

  def dispatched_refs(executor)
    executor.dispatches.map(&:node)
  end

  # The stream's order: each event's kind, ref and (for a state) state.
  # The `check` findings every pass says first are left out — the
  # fixtures' opaque nodes are notices on every pass — so a sequence
  # reads the pass's derivation alone; a test of the findings reads
  # them by kind.
  def sequence_of(events)
    without_checks(events).map { |event| [event.kind, event.fields["ref"], event.fields["state"]] }
  end

  def without_checks(events)
    events.reject { |event| event.kind == "check" }
  end

  def kinds_of(events)
    without_checks(events).map(&:kind)
  end

  # What a `--reach` build does in one plan beyond the subtree.
  def departure(runs: [], waits_on: {})
    Dev::Plan::Orchestrator::Departure.new(runs: runs, waits_on: waits_on)
  end

  # A claim through the fake port: each assignee write recorded, the
  # assignees read back answered (plans#139, *driving is claiming*).
  def claim_through(issues)
    ->(ref, identity) { issues.assign(ref, identity.login) }
  end

  test "one pass reports every node of the plan and starts the ready ones, as nodes of their plan" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, events = build(linear_store, executor)

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then "both nodes are members and reported; the unblocked one was dispatched for its plan, on no base"
    pass.members == refs("dev#10", "dev#11")
    states_of(events) == { "d3mlabs/dev#10" => "running", "d3mlabs/dev#11" => "blocked" }
    pass.dispatched.size == 1
    executor.dispatches.map { |dispatch| [dispatch.plan, dispatch.node, dispatch.bases] } == [[ref("plans#1"), ref("dev#10"), []]]
    dispatch_event = events.find { |event| event.kind == "dispatch" }
    dispatch_event.fields.fetch("id") == executor.dispatches.fetch(0).id
    dispatch_event.fields.fetch("run") == "fake:#{executor.dispatches.fetch(0).id}"
    dispatch_event.line(from: "d3mlabs/dev") == "{{v}} dispatched dev#10 of plans#1 — #{executor.dispatches.fetch(0).id}"
  end

  # plans#139, *the driver is the assignee* (dev#1295), *the driver is a
  # column, not a state* (dev#1383): a relay starts the ready leaves
  # whose driver is its identity and no other — a filter over `ready`,
  # never a state. The driver is read from the assignees, inherited down
  # the tree, so a leaf under the root alone is the root's driver's; a
  # leaf a developer took, or a whole sub-plan handed to one, is theirs —
  # a `ready` row whose `driver` names them, never a dispatch; a leaf
  # under a plan nobody was handed is nobody's — its `driver` is null.
  test "a pass starts the leaves this identity drives alone: one assigned to another login, a subtree assigned to one, and a plan with no driver are ready rows, never dispatches" do
    Given "the root the driver's; dev#12 a developer's own; the sub-plan plans#2 another developer's with dev#21 under it; plans#3 nobody's with dev#30 under it"
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: DRIVEN)
      .add("dev#10", title: "Inherits the root's", parent: "plans#1")
      .add("dev#12", title: "A developer's own", parent: "plans#1", assignees: ["jpduchesne"])
      .add("plans#2", title: "Another developer's sub-plan", parent: "plans#1", assignees: ["alice"])
      .add("dev#21", title: "Under the sub-plan", parent: "plans#2")
      .add("plans#3", title: "Nobody's plan")
      .add("dev#30", title: "Under nobody's plan", parent: "plans#3")
    executor = FakePlanExecutor.new
    orchestrator, events = build(store, executor)

    When
    pass = orchestrator.reconcile(ref("plans#1"))
    nobodys = orchestrator.reconcile(ref("plans#3"))

    Then "the inheriting leaf alone is dispatched; the others read ready with their driver in the column and no reason, the sub-plan the sum of its leaf"
    dispatched_refs(executor) == refs("dev#10")
    states_of(events).slice("d3mlabs/dev#10", "d3mlabs/dev#12", "d3mlabs/dev#21", "d3mlabs/plans#2", "d3mlabs/dev#30") == {
      "d3mlabs/dev#10" => "running", "d3mlabs/dev#12" => "ready", "d3mlabs/dev#21" => "ready", "d3mlabs/plans#2" => "ready",
      "d3mlabs/dev#30" => "ready"
    }
    events.select { |event| event.kind == "state" }.to_h { |event| [event.fields.fetch("ref"), event.fields.fetch("driver")] } == {
      "d3mlabs/dev#10" => "d3mlabs-buildhost", "d3mlabs/dev#12" => "jpduchesne", "d3mlabs/dev#21" => "alice", "d3mlabs/plans#2" => "alice",
      "d3mlabs/dev#30" => nil
    }
    events.select { |event| event.kind == "state" }.map { |event| event.fields.fetch("state") }.none?("driven-by")
    events.select { |event| event.kind == "state" }.to_h { |event| [event.fields.fetch("ref"), event.fields.fetch("reason")] }.values_at(
      "d3mlabs/dev#12", "d3mlabs/plans#2", "d3mlabs/dev#30"
    ) == [nil, nil, nil]
    pass.states.values_at(ref("dev#12"), ref("dev#21")) == [State::Ready, State::Ready]
    nobodys.states == { ref("dev#30") => State::Ready }
  end

  test "the tally counts the ready leaves left to other drivers — or to nobody — as `driven by`, beside the held; a ready leaf of the identity's is never among them" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: DRIVEN)
      .add("dev#10", title: "Held", parent: "plans#1", labels: ["held"])
      .add("dev#11", title: "Another's, held", parent: "plans#1", assignees: ["jpduchesne"], labels: ["held"])
      .add("dev#12", title: "Another's", parent: "plans#1", assignees: ["jpduchesne"])
      .add("plans#3", title: "Nobody's plan")
      .add("dev#30", title: "Under nobody's plan", parent: "plans#3")
    orchestrator, _events = build(store, FakePlanExecutor.new)
    over_nobodys, _nobodys_events = build(store, FakePlanExecutor.new)

    When
    tally = orchestrator.run(ref("plans#1"), watch: false)
    nobodys = over_nobodys.run(ref("plans#3"), watch: false)

    Then "the held ones are held whoever drives them; the ready one another drives is driven by"
    tally.line(from: "d3mlabs/dev") == "tally — held: dev#10, dev#11 · driven by: dev#12"
    tally.fields.values_at("held", "driven_by") == [["d3mlabs/dev#10", "d3mlabs/dev#11"], ["d3mlabs/dev#12"]]
    tally.driven_by == refs("dev#12")
    nobodys.line(from: "d3mlabs/dev") == "tally — driven by: dev#30"
  end

  test "every pass runs under the tick lock the driver is built with: handed the plan's ref around the whole pass — its read and its dispatches inside — and its answer is the pass's (plans#139)" do
    Given "a tick lock that records when it is entered and left, around what the executor sees"
    executor = FakePlanExecutor.new
    trace = []
    tick_lock = lambda do |plan, pass|
      trace << [:held, plan, executor.dispatches.size]
      pass.call.tap { trace << [:released, plan, executor.dispatches.size] }
    end
    orchestrator, = build(linear_store, executor, tick_lock: tick_lock)

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then "the lock was taken before the pass dispatched and let go after; the pass came back through it"
    trace == [[:held, ref("plans#1"), 0], [:released, ref("plans#1"), 1]]
    pass.dispatched.size == 1
  end

  test "the default tick lock holds nothing: the pass runs at once and is the answer" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, = build(linear_store, executor)

    When
    pass = Dev::Plan::Orchestrator::DEFAULT_TICK_LOCK.call(ref("plans#1"), -> { orchestrator.reconcile(ref("plans#1")) })

    Then
    pass.is_a?(Dev::Plan::Orchestrator::Pass)
    pass.dispatched.size == 1
  end

  test "the loop runs a node when its own blockers finish, stacked on their PRs, and ends on the tally" do
    Given "the first node's run ends with a PR on it, then the second's"
    store = linear_store
    executor = FakePlanExecutor.new
      .finish(ref("dev#10")) { store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base")) }
      .finish(ref("dev#11")) do
        store.add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"], pull_request: pr("ai/11-dep"))
      end
    orchestrator, events = build(store, executor)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "the dependent was dispatched once its blocker was built, on the blocker's head; both end built"
    dispatched_refs(executor) == refs("dev#10", "dev#11")
    executor.dispatches.fetch(1).bases == ["ai/10-base"]
    tally.refs(State::Built) == refs("dev#10", "dev#11")
    tally.fields == {
      "plan" => "d3mlabs/plans#1", "built" => ["d3mlabs/dev#10", "d3mlabs/dev#11"], "failed" => [], "busy" => [],
      "held" => [], "driven_by" => [], "not_planned" => [], "manual" => [], "stopped" => [], "continuing" => [], "worktrees" => {}, "logs" => {}
    }
    events.last.equal?(tally)
    tally.line(from: "d3mlabs/dev") == "tally — built: dev#10, dev#11"
  end

  test "under watch the loop waits at most one tick and derives again whether or not a pass ended: a PR merged by hand reads done at the tick, the pass still in flight (dev#1178)" do
    Given "a plan of one node; by the first tick its PR was merged by hand, the pass still running; the pass ends at the second wait"
    store = FakePlanStore.new.add("plans#1", title: "Plan", assignees: DRIVEN).add("dev#10", title: "Base", parent: "plans#1")
    executor = FakePlanExecutor.new
      .tick { store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base", merged: true)) }
      .finish(ref("dev#10"))
    orchestrator, events = build(store, executor, watch_tick: 45)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "each wait was bounded by the tick; the tick's pass said done with the run in flight; one dispatch in all"
    executor.waits == [45, 45]
    sequence_of(events) == [
      ["state", "d3mlabs/dev#10", "ready"],
      ["dispatch", "d3mlabs/dev#10", nil],
      ["state", "d3mlabs/dev#10", "running"],
      ["state", "d3mlabs/dev#10", "done"],
      ["state", "d3mlabs/dev#10", "done"],
      ["tally", nil, nil],
    ]
    dispatched_refs(executor) == refs("dev#10")
    tally.fields.except("plan").values.all?(&:empty?)
  end

  test "a tick that changed nothing says every member's state again and starts nothing: a node still running is running, never dispatched twice (dev#1178)" do
    Given "a pass in flight over two ticks before it ends with a PR; the dependent's pass then ends with its own"
    store = linear_store
    executor = FakePlanExecutor.new
      .tick
      .tick
      .finish(ref("dev#10")) { store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base")) }
      .finish(ref("dev#11")) do
        store.add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"], pull_request: pr("ai/11-dep"))
      end
    orchestrator, events = build(store, executor)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "four waits — the second idle tick stretched (dev#1222); both nodes said at each tick as they were; each node dispatched once"
    executor.waits == [TICK, TICK, TICK * 2, TICK]
    sequence_of(events).first(7) == [
      ["state", "d3mlabs/dev#10", "ready"],
      ["state", "d3mlabs/dev#11", "blocked"],
      ["dispatch", "d3mlabs/dev#10", nil],
      ["state", "d3mlabs/dev#10", "running"],
      ["state", "d3mlabs/dev#10", "running"],
      ["state", "d3mlabs/dev#11", "blocked"],
      ["state", "d3mlabs/dev#10", "running"],
    ]
    dispatched_refs(executor) == refs("dev#10", "dev#11")
    tally.refs(State::Built) == refs("dev#10", "dev#11")
  end

  test "a run that failed leaves the node failed, not retried, its dependent blocked; the tally names it" do
    Given
    store = linear_store
    executor = FakePlanExecutor.new.finish(ref("dev#10"), Run::Outcome::Failure)
    orchestrator, events = build(store, executor)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then
    dispatched_refs(executor) == refs("dev#10")
    states_of(events) == { "d3mlabs/dev#10" => "failed", "d3mlabs/dev#11" => "blocked" }
    tally.refs(State::Failed) == refs("dev#10")
    tally.line(from: PLANS) == "tally — failed: dev#10"
  end

  # plans#133: the failure is a mark on the node. A driver never dispatches
  # a node carrying `failed`, nor one whose run record says so without the
  # label (a pass that died before writing it); one resumed — the label
  # off, no record touched — derives ready and is dispatched at the next
  # pass.
  test "a node labelled failed is not dispatched, nor one whose stale run record failed without the label; the resumed node is, at the next pass" do
    Given "one node carrying the label and no record, one carrying a failure record and no label"
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: DRIVEN)
      .add("dev#10", title: "Labelled", parent: "plans#1", labels: ["failed"])
      .add("dev#11", title: "Recorded", parent: "plans#1")
    executor = FakePlanExecutor.new.seed(ref("dev#11"), run_of(Run::Status::Completed, Run::Outcome::Failure))
    orchestrator, _events = build(store, executor)

    When "a pass; then `resume` took the label off and a pass again"
    before = orchestrator.reconcile(ref("plans#1"))
    store.add("dev#10", title: "Labelled", parent: "plans#1")
    after = orchestrator.reconcile(ref("plans#1"))

    Then "nothing ran before; the resumed node alone runs after, the other's record still standing"
    before.dispatched.empty?
    before.derived.fetch(ref("dev#10")).state == State::Failed
    before.derived.fetch(ref("dev#11")).state == State::Failed
    after.dispatched.map(&:node) == refs("dev#10")
    after.derived.fetch(ref("dev#11")).state == State::Failed
    dispatched_refs(executor) == refs("dev#10")
    executor.status(refs("dev#11")).fetch(ref("dev#11")).outcome == Run::Outcome::Failure
  end

  test "an interrupt while a pass is in flight stops the executor and ends the loop on a tally naming the stopped node; one during the first derivation tallies nothing (dev#1161)" do
    Given "an executor whose wait is the interrupt, and a store whose read is"
    store = linear_store
    executor = FakePlanExecutor.new
    executor.define_singleton_method(:wait) { |timeout:, woken: nil| raise Interrupt }
    orchestrator, events = build(store, executor)
    unread = linear_store
    unread.define_singleton_method(:fetch) { |_ref| raise Interrupt }
    early_executor = FakePlanExecutor.new
    early, early_events = build(unread, early_executor)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)
    early_tally = early.run(ref("plans#1"), watch: true)

    Then "the base's pass was stopped and is the tally's `stopped`, its dependent still blocked; the tally is the last event either way"
    executor.stopped == refs("dev#10")
    tally.stopped == refs("dev#10")
    tally.line(from: PLANS) == "tally — stopped: dev#10"
    tally.fields.fetch("stopped") == ["d3mlabs/dev#10"]
    states_of(events) == { "d3mlabs/dev#10" => "running", "d3mlabs/dev#11" => "blocked" }
    events.last.equal?(tally)
    early_executor.stopped == []
    early_tally.line(from: PLANS) == "tally: nothing built, failed, busy, held, driven by, not planned or manual"
    early_events == [early_tally]
  end

  test "an interrupt over an executor whose stop ends nothing — the dispatched one: the runs are GitHub's — tallies the runs still in flight under `continuing` (dev#1213)" do
    Given "an executor whose runs are the forge's, whose wait is the interrupt and whose stop leaves every run where it is"
    executor = FakePlanExecutor.new(run_url: "https://github.com/d3mlabs/dev/actions/runs/")
    executor.define_singleton_method(:wait) { |timeout:, woken: nil| raise Interrupt }
    executor.define_singleton_method(:stop) { [] }
    orchestrator, events = build(linear_store, executor)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "nothing was stopped; the base's run continues and the tally says so; its dependent is still blocked"
    tally.stopped == []
    tally.continuing == refs("dev#10")
    tally.line(from: PLANS) == "tally — continuing on GitHub: dev#10"
    states_of(events) == { "d3mlabs/dev#10" => "running", "d3mlabs/dev#11" => "blocked" }
    events.last.equal?(tally)
  end

  # A clock the loop reads and the fake sleeper and executor advance.
  class FakeClock
    attr_reader :now

    def initialize(now)
      @now = now
    end

    def advance(seconds)
      @now += seconds
    end

    def to_proc
      -> { @now }
    end
  end

  T0 = Time.utc(2026, 12, 28, 11, 30, 0)

  test "a reach read GitHub refuses for its rate limit mid-loop holds the driver until the reset — attending the executor while a pass is in flight — then derives again: the build ends on its tally (dev#1222)" do
    Given "one node in flight; the second pass is refused until 90 s from now; the pass ends during the hold and GitHub then shows its PR"
    clock = FakeClock.new(T0)
    sleeps = []
    store = FakePlanStore.new.add("plans#1", title: "Plan", assignees: DRIVEN).add("dev#10", title: "Base", parent: "plans#1")
    executor = FakePlanExecutor.new
      .tick { store.refuse_next(Dev::Plan::Store::RateLimitedError.new("gh: API rate limit exceeded", resets_at: T0 + 90)) }
      .finish(ref("dev#10")) do
        clock.advance(90)
        store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base"))
      end
    orchestrator, events = build(store, executor, clock: clock.to_proc, sleeper: ->(seconds) { sleeps << seconds })

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "the hold was said with its instant, waited on the executor for what remained, and the tally is the build's last word"
    executor.waits == [TICK, 90]
    sleeps == []
    waits = events.select { |event| event.kind == "wait" }
    waits.size == 1
    waits.fetch(0).fields == { "plan" => "d3mlabs/plans#1", "until" => "2026-12-28T11:31:30Z", "reason" => "gh: API rate limit exceeded" }
    waits.fetch(0).line(from: PLANS) == "{{i}} waiting until 2026-12-28T11:31:30Z — gh: API rate limit exceeded"
    tally.refs(State::Built) == refs("dev#10")
    events.last.equal?(tally)
  end

  test "a rate limit met with nothing in flight is slept through, then the loop goes on; one on the first pass is a plain refusal (dev#1222)" do
    Given "the only pass ends at the first wait; the pass after is refused for 60 s; and a second driver whose first read is refused"
    clock = FakeClock.new(T0)
    sleeps = []
    store = FakePlanStore.new.add("plans#1", title: "Plan", assignees: DRIVEN).add("dev#10", title: "Base", parent: "plans#1")
    executor = FakePlanExecutor.new.finish(ref("dev#10")) do
      store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base"))
      store.refuse_next(Dev::Plan::Store::RateLimitedError.new("gh: API rate limit exceeded", resets_at: T0 + 60))
    end
    sleeper = lambda do |seconds|
      sleeps << seconds
      clock.advance(seconds)
    end
    orchestrator, events = build(store, executor, clock: clock.to_proc, sleeper: sleeper)
    refused = FakePlanStore.new.add("plans#1", title: "Plan", assignees: DRIVEN)
    refused.refuse_next(Dev::Plan::Store::RateLimitedError.new("gh: API rate limit exceeded", resets_at: T0 + 60))
    early, early_events = build(refused, FakePlanExecutor.new, clock: clock.to_proc, sleeper: ->(seconds) { sleeps << seconds })

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "one sleep of the remaining 60 s, the wait said once, the node built; the refused driver raised and said nothing"
    sleeps == [60]
    events.count { |event| event.kind == "wait" } == 1
    tally.refs(State::Built) == refs("dev#10")
    events.last.equal?(tally)
    assert_raises(Dev::Plan::Store::RateLimitedError) { early.run(ref("plans#1"), watch: true) }.resets_at == T0 + 60
    early_events == []
  end

  test "any other error mid-loop writes the tally as the last pass left it, carrying the error, before it propagates; one on the first pass is a plain refusal (dev#1222)" do
    Given "a pass in flight whose second read raises; and a driver whose first read raises"
    store = linear_store
    executor = FakePlanExecutor.new.tick { store.refuse_next(RuntimeError.new("gh api graphql failed: 502")) }
    orchestrator, events = build(store, executor)
    refused = linear_store.refuse_next(RuntimeError.new("gh api graphql failed: 502"))
    early, early_events = build(refused, FakePlanExecutor.new)

    When
    error = assert_raises(RuntimeError) { orchestrator.run(ref("plans#1"), watch: true) }

    Then "the error is the caller's; the tally was emitted last, naming it, the node still running under no count"
    error.message == "gh api graphql failed: 502"
    tally = events.last
    tally.kind == "tally"
    tally.fields.fetch("error") == "gh api graphql failed: 502"
    tally.fields.fetch("built") == []
    tally.line(from: PLANS) == "tally: nothing built, failed, busy, held, driven by, not planned or manual — error: gh api graphql failed: 502"
    Dev::Plan::BuildEvent::Tally.from_h(JSON.parse(tally.json)).line(from: PLANS) == tally.line(from: PLANS)
    executor.stopped == []
    assert_raises(RuntimeError) { early.run(ref("plans#1"), watch: true) }.message == "gh api graphql failed: 502"
    early_events == []
  end

  test "the tick stretches while nothing moves — doubled per pass that changed no state and started nothing, to eight ticks — and comes back to one tick on a change (dev#1222)" do
    Given "a pass in flight over five ticks that change nothing, then ending with a PR; the dependent's pass ends at the next wait"
    store = linear_store
    executor = FakePlanExecutor.new
      .tick.tick.tick.tick.tick
      .finish(ref("dev#10")) { store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base")) }
      .finish(ref("dev#11")) do
        store.add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"], pull_request: pr("ai/11-dep"))
      end
    orchestrator, _events = build(store, executor)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "the pass after the dispatch read the node running — a change; each idle pass after doubled the wait up to the cap; the pass that built the base and started the dependent brought it back"
    executor.waits == [TICK, TICK, TICK * 2, TICK * 4, TICK * 8, TICK * 8, TICK]
    tally.refs(State::Built) == refs("dev#10", "dev#11")
  end

  test "a paused driver derives and says every state and starts nothing, the loop going on asleep while nothing runs; the flag lifted, the next pass dispatches; " \
       "the flag is said on the stream when it changes (dev#1225)" do
    Given "a driver started paused; from the second sleep on, the flag is lifted; the base's pass ends with a PR and sets the flag again while the dependent is ready"
    store = linear_store
    paused = true
    sleeps = []
    sleeper = lambda do |seconds|
      sleeps << seconds
      paused = false if sleeps.size >= 2
    end
    executor = FakePlanExecutor.new
      .finish(ref("dev#10")) do
        store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base"))
        paused = true
      end
      .finish(ref("dev#11")) do
        store.add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"], pull_request: pr("ai/11-dep"))
      end
    orchestrator, events = build(store, executor, sleeper: sleeper, paused: -> { paused })

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "asleep while paused with nothing running — the second sleep stretched, the third back to a tick after the base's change — on the executor while a pass ran; " \
         "the base dispatched once the flag lifted, the dependent held ready under the flag until it lifted again; the tally is as ever"
    sleeps == [TICK, TICK * 2, TICK]
    executor.waits == [TICK, TICK]
    dispatched_refs(executor) == refs("dev#10", "dev#11")
    sequence_of(events) == [
      ["pause", nil, nil],
      ["state", "d3mlabs/dev#10", "ready"],
      ["state", "d3mlabs/dev#11", "blocked"],
      ["state", "d3mlabs/dev#10", "ready"],
      ["state", "d3mlabs/dev#11", "blocked"],
      ["pause", nil, nil],
      ["state", "d3mlabs/dev#10", "ready"],
      ["state", "d3mlabs/dev#11", "blocked"],
      ["dispatch", "d3mlabs/dev#10", nil],
      ["state", "d3mlabs/dev#10", "running"],
      ["pause", nil, nil],
      ["state", "d3mlabs/dev#10", "built"],
      ["state", "d3mlabs/dev#11", "ready"],
      ["pause", nil, nil],
      ["state", "d3mlabs/dev#10", "built"],
      ["state", "d3mlabs/dev#11", "ready"],
      ["dispatch", "d3mlabs/dev#11", nil],
      ["state", "d3mlabs/dev#11", "running"],
      ["state", "d3mlabs/dev#10", "built"],
      ["state", "d3mlabs/dev#11", "built"],
      ["tally", nil, nil],
    ]
    pauses = events.select { |event| event.kind == "pause" }
    pauses.map(&:paused?) == [true, false, true, false]
    pauses.fetch(0).fields == { "plan" => "d3mlabs/plans#1", "paused" => true }
    pauses.fetch(0).line(from: PLANS) == "{{i}} paused — every pass derives and reports, nothing dispatched"
    pauses.fetch(1).line(from: PLANS) == "{{i}} driving — the ready nodes dispatch"
    tally.refs(State::Built) == refs("dev#10", "dev#11")
    events.last.equal?(tally)
  end

  test "a paused driver stopped tallies as today: the pass in flight ended under `stopped` (dev#1225)" do
    Given "a driver paused by hand after its base was dispatched, the pass still running; the wait under the flag is the interrupt"
    store = linear_store
    paused = false
    executor = FakePlanExecutor.new.tick { paused = true }
    executor.define_singleton_method(:wait) do |timeout:, woken: nil|
      raise Interrupt if paused

      super(timeout:, woken:)
    end
    orchestrator, events = build(store, executor, paused: -> { paused })

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "the pass after the flag was set said it and started nothing; the stop ended the base's pass and the tally names it"
    events.count { |event| event.kind == "pause" } == 1
    dispatched_refs(executor) == refs("dev#10")
    executor.stopped == refs("dev#10")
    tally.stopped == refs("dev#10")
    tally.line(from: PLANS) == "tally — stopped: dev#10"
    states_of(events) == { "d3mlabs/dev#10" => "running", "d3mlabs/dev#11" => "blocked" }
    events.last.equal?(tally)
  end

  test "an attended driver idles at a lull while a member is open — asleep, the wait stretching as under any idle pass — dispatches what a later pass finds ready, " \
       "and ends on the tally once every member is done; an unattended driver ends at the lull as today (dev#1232)" do
    Given "a plan whose base is held, so the first pass starts nothing; by the second sleep the hold is lifted by hand, by the fourth both PRs are merged"
    store = held_base_store
    sleeps = []
    sleeper = lambda do |seconds|
      sleeps << seconds
      store.add("dev#10", title: "Base", parent: "plans#1") if sleeps.size == 2
      if sleeps.size == 4
        store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base", merged: true))
        store.add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"], pull_request: pr("ai/11-dep", merged: true))
      end
    end
    executor = FakePlanExecutor.new
      .finish(ref("dev#10")) { store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base")) }
      .finish(ref("dev#11")) do
        store.add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"], pull_request: pr("ai/11-dep"))
      end
    orchestrator, events = build(store, executor, sleeper: sleeper, attended: true)
    unattended_sleeps = []
    unattended, unattended_events = build(held_base_store, FakePlanExecutor.new, sleeper: ->(seconds) { unattended_sleeps << seconds })

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)
    unattended_tally = unattended.run(ref("plans#1"), watch: true)

    Then "asleep at the first lull, the second sleep stretched; the base dispatched once the hold lifted; asleep again with both built until their PRs merged; " \
         "every idle pass said the states again; the unattended driver tallied at its first pass"
    sleeps == [TICK, TICK * 2, TICK, TICK * 2]
    executor.waits == [TICK, TICK]
    dispatched_refs(executor) == refs("dev#10", "dev#11")
    sequence_of(events) == [
      ["state", "d3mlabs/dev#10", "held"],
      ["state", "d3mlabs/dev#11", "blocked"],
      ["state", "d3mlabs/dev#10", "held"],
      ["state", "d3mlabs/dev#11", "blocked"],
      ["state", "d3mlabs/dev#10", "ready"],
      ["state", "d3mlabs/dev#11", "blocked"],
      ["dispatch", "d3mlabs/dev#10", nil],
      ["state", "d3mlabs/dev#10", "running"],
      ["state", "d3mlabs/dev#10", "built"],
      ["state", "d3mlabs/dev#11", "ready"],
      ["dispatch", "d3mlabs/dev#11", nil],
      ["state", "d3mlabs/dev#11", "running"],
      ["state", "d3mlabs/dev#10", "built"],
      ["state", "d3mlabs/dev#11", "built"],
      ["state", "d3mlabs/dev#10", "built"],
      ["state", "d3mlabs/dev#11", "built"],
      ["state", "d3mlabs/dev#10", "done"],
      ["state", "d3mlabs/dev#11", "done"],
      ["tally", nil, nil],
    ]
    tally.fields.except("plan").values.all?(&:empty?)
    events.last.equal?(tally)
    unattended_sleeps == []
    unattended_tally.refs(State::Held) == refs("dev#10")
    unattended_events.last.equal?(unattended_tally)
  end

  # The driver's wake (dev#1281): a wait between passes sliced, each
  # slice asking whether the record's wake moved since the pass began.
  test "a driver with a wake sleeps a lull in one-second slices and runs its next pass within a slice of the wake moving (dev#1281)" do
    Given "an attended driver at a lull, its wake touched by hand during the third slice, the PRs merged by then so the pass after ends the build"
    store = held_base_store
    woken_at = nil
    sleeps = []
    sleeper = lambda do |seconds|
      sleeps << seconds
      if sleeps.size == 3
        store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base", merged: true))
        store.add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"], pull_request: pr("ai/11-dep", merged: true))
        woken_at = T0
      end
    end
    orchestrator, events = build(store, FakePlanExecutor.new, sleeper: sleeper, attended: true, wake: -> { woken_at })

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "three slices of a second, the tick left unslept once the wake moved; two passes, the second the tally's"
    sleeps == [1, 1, 1]
    events.count { |event| event.kind == "state" } == 4
    tally.fields.except("plan").values.all?(&:empty?)
    events.last.equal?(tally)
  end

  test "the wake is read at a pass's start and compared after it: touches during a pass are one more pass at once, not one per touch; the wait after is the stretched tick, sliced (dev#1281)" do
    Given "a lull whose first pass sees the wake moved twice under it; during the first slice after the pass at once, the PRs are merged"
    store = held_base_store
    woken_at = nil
    passes = 0
    paused = lambda do
      passes += 1
      # Two touches during the first pass: the second overwrites the first, as a second touch dates the same file.
      woken_at = T0 + 2 if passes == 1
      false
    end
    sleeps = []
    sleeper = lambda do |seconds|
      sleeps << seconds
      store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base", merged: true))
      store.add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"], pull_request: pr("ai/11-dep", merged: true))
    end
    orchestrator, events = build(store, FakePlanExecutor.new, sleeper: sleeper, paused: paused, attended: true, wake: -> { woken_at })

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "no sleep before the second pass; the doubled tick slept whole in slices before the third, which tallies: three passes for two touches"
    passes == 3
    sleeps == [1] * (TICK * 2)
    events.count { |event| event.kind == "state" } == 6
    events.last.equal?(tally)
  end

  test "a wait on the executor carries the wake when the driver has one and none otherwise; a hold for the store's budget is never cut short by a wake (dev#1281)" do
    Given "a base in flight; its pass ends with a PR and a refused read for 60 s; the wake moves during the hold"
    clock = FakeClock.new(T0)
    woken_at = nil
    sleeps = []
    store = FakePlanStore.new.add("plans#1", title: "Plan", assignees: DRIVEN).add("dev#10", title: "Base", parent: "plans#1")
    executor = FakePlanExecutor.new.finish(ref("dev#10")) do
      store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base"))
      store.refuse_next(Dev::Plan::Store::RateLimitedError.new("gh: API rate limit exceeded", resets_at: T0 + 60))
    end
    sleeper = lambda do |seconds|
      sleeps << seconds
      woken_at = T0
      clock.advance(seconds)
    end
    orchestrator, = build(store, executor, clock: clock.to_proc, sleeper: sleeper, wake: -> { woken_at })
    unwoken_store = FakePlanStore.new.add("plans#1", title: "Plan", assignees: DRIVEN).add("dev#10", title: "Base", parent: "plans#1")
    unwoken_executor = FakePlanExecutor.new.finish(ref("dev#10")) do
      unwoken_store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base"))
    end
    unwoken, = build(unwoken_store, unwoken_executor, clock: clock.to_proc)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)
    unwoken.run(ref("plans#1"), watch: true)

    Then "the one wait on the executor was handed a wake; the hold slept its 60 s whole; the driver without a wake handed none"
    executor.waits == [TICK]
    executor.wakers.map { |waker| waker.nil? } == [false]
    sleeps == [60]
    tally.refs(State::Built) == refs("dev#10")
    unwoken_executor.wakers == [nil]
  end

  test "a restarted driver re-derives: a run #{label} is the node's state, never a second dispatch" do
    Given
    executor = FakePlanExecutor.new.seed(ref("dev#10"), run_of(status))
    orchestrator, events = build(linear_store, executor)

    When
    orchestrator.reconcile(ref("plans#1"))

    Then
    executor.dispatches.empty?
    states_of(events).fetch("d3mlabs/dev#10") == expected

    Where
    label           | status                  | expected
    "in progress"   | Run::Status::InProgress | "running"
    "still queued"  | Run::Status::Queued     | "queued"
  end

  test "a dispatched node is reported again after its dispatch, as the run the executor answered — #{label} — never left at `ready` until the next pass (dev#1162)" do
    Given "an executor whose dispatch answers a run #{label}"
    executor = FakePlanExecutor.new(dispatched_as: status)
    orchestrator, events = build(linear_store, executor)

    When
    orchestrator.reconcile(ref("plans#1"))

    Then "the pre-dispatch derivation, the dispatch, then the node's state as its run is; the dependent is said once"
    sequence_of(events) == [
      ["state", "d3mlabs/dev#10", "ready"],
      ["state", "d3mlabs/dev#11", "blocked"],
      ["dispatch", "d3mlabs/dev#10", nil],
      ["state", "d3mlabs/dev#10", expected],
    ]
    after = events.last
    after.fields.fetch("run") == "fake:#{executor.dispatches.fetch(0).id}"
    after.fields.fetch("glyph") == glyph
    after.line(from: "d3mlabs/dev") == "#{glyph} #{expected.ljust(11)} dev#10  Base — fake:#{executor.dispatches.fetch(0).id}"

    Where
    label                                 | status                  | expected  | glyph
    "in progress (the local executor)"    | Run::Status::InProgress | "running" | "⏳"
    "queued (the dispatching executor)"   | Run::Status::Queued     | "queued"  | "🕒"
  end

  test "under --reach a sub-plan blocker's leaf is started here and reported running after the dispatch; the sub-plan is a row derived from it, never dispatched (plans#139)" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, events = build(sub_plan_blocker_store, executor, reach: true)

    When
    orchestrator.reconcile(ref("plans#105"))

    Then "the one dispatch is the leaf's, for its own plan; the sub-plan's row follows it to running in the same pass; no event names a dispatch of the sub-plan"
    sequence_of(events) == [
      ["state", "d3mlabs/ai-flow#252", "blocked"],
      ["state", "d3mlabs/plans#104", "ready"],
      ["state", "d3mlabs/dev#40", "ready"],
      ["dispatch", "d3mlabs/dev#40", nil],
      ["state", "d3mlabs/dev#40", "running"],
      ["state", "d3mlabs/plans#104", "running"],
    ]
    executor.dispatches.map { |dispatch| [dispatch.plan, dispatch.node] } == [[ref("plans#104"), ref("dev#40")]]
    events.find { |event| event.kind == "dispatch" }.fields.key?("sub_plan") == false
    events.fetch(-2).fields.fetch("run") == "fake:#{executor.dispatches.fetch(0).id}"
    events.last.fields.fetch("run").nil?
  end

  test "a node whose run succeeded is not started again while GitHub has yet to show its mark: it reads unmarked, the mark its reason" do
    Given "the executor ran the node to success; the store shows no PR yet"
    executor = FakePlanExecutor.new.seed(ref("dev#10"), run_of(Run::Status::Completed, Run::Outcome::Success))
    orchestrator, events = build(linear_store, executor)

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then "the node reads unmarked, not ready; nothing was dispatched"
    states_of(events).fetch("d3mlabs/dev#10") == "unmarked"
    events.find { |event| event.kind == "state" }.fields.fetch("reason") == Dev::Plan::Derivation::Derived::UNSEEN_MARK
    executor.dispatches.empty?
    pass.dispatched.empty?
  end

  # dev#1280's stall of 2026-12-30 under plans#135 (plans#139, *one driver
  # per tree*): the sub-plan's driver ended at a lull, and the parent —
  # reading the driver's run as it reads a leaf's — never started it
  # again, so the leaf that became ready under it stayed ready for good.
  # There is no sub-plan driver to start anymore: the one driver starts
  # the grandchild leaf itself, the pass its blockers are built.
  test "the root's driver starts a grandchild leaf itself once its blockers are built; the sub-plan above it is a row, never dispatched; " \
       "a leaf whose own run succeeded with no mark yet is not started (dev#1280, plans#139)" do
    Given "dev#1283 merged, so its dependent dev#1280 under the sub-plan is ready; dev#1279's pass succeeded and its PR is not yet read"
    store = FakePlanStore.new
      .add("plans#106", title: "Program", assignees: DRIVEN)
      .add("plans#135", title: "The board", parent: "plans#106")
      .add("dev#1283", title: "Presenter", parent: "plans#135", pull_request: pr("ai/1283-presenter", merged: true))
      .add("dev#1280", title: "Model", parent: "plans#135", blocked_by: ["dev#1283"])
      .add("dev#1279", title: "View", parent: "plans#106")
    executor = FakePlanExecutor.new.seed(ref("dev#1279"), run_of(Run::Status::Completed, Run::Outcome::Success))
    orchestrator, events = build(store, executor)

    When
    pass = orchestrator.reconcile(ref("plans#106"))

    Then "the one dispatch is the grandchild's, for the sub-plan it is a node of; the sub-plan reads ready then running off its leaf; dev#1279 reads unmarked"
    executor.dispatches.map { |dispatch| [dispatch.plan, dispatch.node] } == [[ref("plans#135"), ref("dev#1280")]]
    pass.dispatched.size == 1
    sequence_of(events).select { |kind, _ref, _state| kind == "state" }.first(4) == [
      ["state", "d3mlabs/plans#135", "ready"],
      ["state", "d3mlabs/dev#1279", "unmarked"],
      ["state", "d3mlabs/dev#1283", "done"],
      ["state", "d3mlabs/dev#1280", "ready"],
    ]
    states_of(events).fetch("d3mlabs/dev#1280") == "running"
    states_of(events).fetch("d3mlabs/plans#135") == "running"
  end

  test "the executor sees no sub-plan dispatch over a two-level tree: every leaf at every depth is started by the one driver, and no run is ever recorded against a sub-plan (plans#139)" do
    Given "a plan of a leaf and a sub-plan of two leaves, the deeper one waiting on its sibling; each pass ends with a PR"
    store = FakePlanStore.new
      .add("plans#1", title: "Root", assignees: DRIVEN)
      .add("dev#10", title: "Base", parent: "plans#1")
      .add("plans#2", title: "Sub-plan", parent: "plans#1")
      .add("dev#21", title: "First of sub", parent: "plans#2")
      .add("dev#22", title: "Second of sub", parent: "plans#2", blocked_by: ["dev#21"])
    executor = FakePlanExecutor.new
      .finish(ref("dev#10")) { store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base")) }
      .finish(ref("dev#21")) { store.add("dev#21", title: "First of sub", parent: "plans#2", pull_request: pr("ai/21-first")) }
      .finish(ref("dev#22")) do
        store.add("dev#22", title: "Second of sub", parent: "plans#2", blocked_by: ["dev#21"], pull_request: pr("ai/22-second"))
      end
    orchestrator, events = build(store, executor)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "three dispatches, each a leaf's for the plan it is a node of; the grandchild on its sibling's head; the sub-plan never dispatched nor asked about"
    executor.dispatches.map { |dispatch| [dispatch.plan, dispatch.node, dispatch.bases] } == [
      [ref("plans#1"), ref("dev#10"), []], [ref("plans#2"), ref("dev#21"), []], [ref("plans#2"), ref("dev#22"), ["ai/21-first"]],
    ]
    executor.asked.flatten.uniq.sort_by(&:to_s) == refs("dev#10", "dev#21", "dev#22").sort_by(&:to_s)
    events.select { |event| event.kind == "dispatch" }.map { |event| event.fields.fetch("ref") }.none? { |each| each.start_with?("d3mlabs/plans#") }
    tally.refs(State::Built) == refs("dev#10", "plans#2", "dev#21", "dev#22")
    states_of(events).fetch("d3mlabs/plans#2") == "built"
  end

  test "two drivers over one executor converge: the second pass starts nothing the first did" do
    Given
    store = linear_store
    executor = FakePlanExecutor.new
    first, _events = build(store, executor)
    second, events = build(store, executor)

    When
    first.reconcile(ref("plans#1"))
    second.reconcile(ref("plans#1"))

    Then
    executor.dispatches.size == 1
    states_of(events).fetch("d3mlabs/dev#10") == "running"
  end

  test "a node ending #{label} lands in the tally under `#{key}`" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: DRIVEN)
      .add("dev#10", title: "Node", parent: "plans#1", labels: labels, closure: closure, pull_request: pull_request)
    executor = FakePlanExecutor.new
    executor.seed(ref("dev#10"), run_of(Run::Status::Completed, outcome)) if outcome
    orchestrator, _events = build(store, executor)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "that bucket names it and no other does"
    tally.fields.fetch(key) == ["d3mlabs/dev#10"]
    tally.fields.except("plan", key).values.all?(&:empty?)
    executor.dispatches.empty?

    Where
    label              | labels     | closure                        | pull_request    | outcome               | key
    "built (open PR)"  | []         | nil                            | OPEN_PR         | nil                   | "built"
    "failed"           | []         | nil                            | nil             | Run::Outcome::Failure | "failed"
    "busy"             | []         | nil                            | nil             | Run::Outcome::Busy    | "busy"
    "held"             | ["held"]   | nil                            | nil             | nil                   | "held"
    "not planned"      | []         | Dev::Plan::Closure::NotPlanned | nil             | nil                   | "not_planned"
    "manual"           | ["manual"] | nil                            | nil             | nil                   | "manual"
  end

  # dev#1240: the label is the failure of a pass that finished. A record
  # that says `failure` with an exit status and no label is a pass that
  # was resumed — or one from before the label — and the node runs again.
  test "a node whose last pass failed and exited, with no `failed` label, is dispatched: the record does not fail it again (dev#1240)" do
    Given "a resumed node: the label gone, the record of its failed pass still on the machine, and a killed sibling whose record has no exit status"
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: DRIVEN)
      .add("dev#10", title: "Resumed", parent: "plans#1")
      .add("dev#11", title: "Killed", parent: "plans#1")
    executor = FakePlanExecutor.new
    executor.seed(ref("dev#10"), Run.new(status: Run::Status::Completed, outcome: Run::Outcome::Failure, url: "local:a", exit_status: 1))
    executor.seed(ref("dev#11"), Run.new(status: Run::Status::Completed, outcome: Run::Outcome::Failure, url: "local:b", exit_status: nil))
    orchestrator, events = build(store, executor)

    When
    orchestrator.reconcile(ref("plans#1"))

    Then "the resumed node ran; the killed one reads failed until someone resumes it"
    dispatched_refs(executor) == [ref("dev#10")]
    states_of(events).fetch("d3mlabs/dev#11") == "failed"
  end

  test "a failed node whose run kept its worktree is tallied with it and the log its pass wrote; a failed run that kept none is not" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: DRIVEN)
      .add("dev#10", title: "Node", parent: "plans#1")
      .add("dev#11", title: "Other", parent: "plans#1")
    executor = FakePlanExecutor.new
    kept = Pathname("/src/dev/.git/dev/worktrees/10")
    log = Pathname("/state/dev/plan-builds/20261223T100000Z-ab12/10.log")
    executor.seed(ref("dev#10"), Run.new(status: Run::Status::Completed, outcome: Run::Outcome::Failure, url: "local:a", worktree: kept, log: log))
    executor.seed(ref("dev#11"), run_of(Run::Status::Completed, Run::Outcome::Failure))
    orchestrator, _events = build(store, executor)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then
    tally.fields.fetch("failed") == ["d3mlabs/dev#10", "d3mlabs/dev#11"]
    tally.fields.fetch("worktrees") == { "d3mlabs/dev#10" => kept.to_s }
    tally.fields.fetch("logs") == { "d3mlabs/dev#10" => log.to_s }
    tally.line(from: "d3mlabs/dev") == "tally — failed: dev#10 (worktree: #{kept}, log: #{log}), dev#11"
  end

  test "a plan whose nodes are all done tallies nothing" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: DRIVEN)
      .add("dev#10", title: "Node", parent: "plans#1", closure: Dev::Plan::Closure::Completed)
    orchestrator, _events = build(store, FakePlanExecutor.new)

    Expect
    orchestrator.run(ref("plans#1"), watch: true).line(from: PLANS) == "tally: nothing built, failed, busy, held, driven by, not planned or manual"
  end

  test "--reach follows a cross-plan edge: the other plan's blocker runs as a node of its plan, reported external with it (dev#1163)" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, events = build(org_store, executor, reach: true)

    When
    departures = orchestrator.departures(ref("plans#95"))
    pass = orchestrator.reconcile(ref("plans#95"))

    Then "the departure names 105 and the node it runs there; the pass covers 95's nodes then 252, " \
         "dispatching 231 for 95 and 252 for 105"
    departures == { ref("plans#105") => departure(runs: refs("ai-flow#252")) }
    pass.members == refs("ai-flow#231", "ai-flow#253", "ai-flow#252")
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.plan] } ==
      [[ref("ai-flow#231"), ref("plans#95")], [ref("ai-flow#252"), ref("plans#105")]]
    external = events.find { |event| event.kind == "state" && event.fields.fetch("ref") == "d3mlabs/ai-flow#252" }
    external.fields.fetch("plan") == "d3mlabs/plans#105"
    external.fields.fetch("external") == true
    external.line(from: "d3mlabs/ai-flow") == "🟢 ready       ai-flow#252  Executor port (plans#105)"
  end

  test "a bare build of a plan leaves the external blocker in place: the dependent waits, naming it, and nothing departs (dev#1163)" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, events = build(org_store, executor)

    When
    pass = orchestrator.reconcile(ref("plans#95"))

    Then
    orchestrator.departures(ref("plans#95")) == {}
    pass.members == refs("ai-flow#231", "ai-flow#253")
    dispatched_refs(executor) == refs("ai-flow#231")
    waiting = events.find { |event| event.kind == "state" && event.fields.fetch("ref") == "d3mlabs/ai-flow#253" }
    waiting.fields.fetch("state") == "blocked"
    waiting.fields.fetch("reason") == "blocked by d3mlabs/ai-flow#231 (ready), d3mlabs/ai-flow#252 (ready)"
  end

  test "a bare build of a leaf a blocker without a PR holds back is refused, naming the blocker and --reach (dev#1163)" do
    Given
    orchestrator, _events = build(org_store(sub_plans_assigned: true), FakePlanExecutor.new)

    When
    error = assert_raises(Dev::Plan::Orchestrator::BlockedLeafError) { orchestrator.reconcile(ref("ai-flow#253")) }

    Then
    error.message == "d3mlabs/ai-flow#253 is blocked by ai-flow#231 (ready), ai-flow#252 (ready) — a blocker with no PR to stack on; " \
      "`--reach` builds it first"
  end

  test "a bare build of a leaf whose blockers have open PRs stacks it on their heads, in edge order (dev#1163)" do
    Given
    store = org_store(sub_plans_assigned: true)
      .add("ai-flow#231", title: "Build node", parent: "plans#95", pull_request: pr("ai/231-build-node"))
      .add("ai-flow#252", title: "Executor port", parent: "plans#105", pull_request: pr("ai/252-port"))
    executor = FakePlanExecutor.new
    orchestrator, events = build(store, executor)

    When
    pass = orchestrator.reconcile(ref("ai-flow#253"))

    Then
    pass.members == refs("ai-flow#253")
    executor.dispatches.map { |dispatch| [dispatch.plan, dispatch.node, dispatch.bases] } ==
      [[ref("plans#95"), ref("ai-flow#253"), ["ai/231-build-node", "ai/252-port"]]]
    events.find { |event| event.kind == "dispatch" }.line(from: "d3mlabs/ai-flow") ==
      "{{v}} dispatched ai-flow#253 of plans#95 on ai/231-build-node, ai/252-port — #{executor.dispatches.fetch(0).id}"
  end

  # dev#1180: a blocker that is built on a PR that cannot merge is no base.
  # The dependent waits on it, the PR named; the blocker stays `built` and
  # is never dispatched again (plans#128) — a hand mends the PR.
  test "a built blocker whose PR is #{label} is no base: the dependent stays blocked naming the PR, the blocker is not re-dispatched" do
    Given
    red = pr("ai/10-base", mergeable: mergeable, checks: checks)
    store = linear_store.add("dev#10", title: "Base", parent: "plans#1", pull_request: red)
    executor = FakePlanExecutor.new
    orchestrator, events = build(store, executor)

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then
    pass.state(ref("dev#10")) == State::Built
    pass.state(ref("dev#11")) == State::Blocked
    executor.dispatches.empty?
    waiting = events.find { |event| event.kind == "state" && event.fields.fetch("ref") == "d3mlabs/dev#11" }
    waiting.fields.fetch("reason") == "blocked by d3mlabs/dev#10 (built, PR #{holdup} — #{red.url})"
    built = events.find { |event| event.kind == "state" && event.fields.fetch("ref") == "d3mlabs/dev#10" }
    built.fields.fetch("pull_request").values_at("mergeable", "checks", "standing") == [mergeable.serialize, checks.serialize, standing]

    Where
    label            | mergeable                                         | checks                                  | holdup           | standing
    "conflicting"    | Dev::Plan::PullRequest::Mergeability::Conflicting | Dev::Plan::PullRequest::Checks::Success | "conflicting"    | "conflicting"
    "red"            | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Failure | "checks failed"  | "red"
    "still checking" | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Pending | "checks running" | "pending"
  end

  test "a bare build of a leaf whose blocker is built on a conflicting PR is refused naming the PR, not --reach: no selection mends it" do
    Given
    red = pr("ai/10-base", mergeable: Dev::Plan::PullRequest::Mergeability::Conflicting)
    store = linear_store.add("dev#10", title: "Base", parent: "plans#1", pull_request: red)
    orchestrator, _events = build(store, FakePlanExecutor.new)

    When
    error = assert_raises(Dev::Plan::Orchestrator::BlockedLeafError) { orchestrator.reconcile(ref("dev#11")) }

    Then
    error.message == "d3mlabs/dev#11 is blocked by dev#10 (built, PR conflicting — #{red.url}) — " \
      "a blocker whose PR is no base until it merges cleanly and green"
  end

  test "under --reach a built blocker whose PR is red is still what the build waits on in the other plan — named, reported built, never run again" do
    Given
    red = pr("ai/252-port", checks: Dev::Plan::PullRequest::Checks::Failure)
    green = pr("ai/231-build-node")
    store = org_store
      .add("ai-flow#231", title: "Build node", parent: "plans#95", pull_request: green)
      .add("ai-flow#252", title: "Executor port", parent: "plans#105", pull_request: red)
    executor = FakePlanExecutor.new
    orchestrator, _events = build(store, executor, reach: true)

    When
    departures = orchestrator.departures(ref("plans#95"))
    pass = orchestrator.reconcile(ref("plans#95"))

    Then
    departures == { ref("plans#105") => departure(runs: refs("ai-flow#252")) }
    executor.dispatches.empty?
    pass.state(ref("ai-flow#252")) == State::Built
    pass.state(ref("ai-flow#253")) == State::Blocked
  end

  test "under --reach a built blocker whose PR is a base departs nowhere: the dependent stacks on it" do
    Given
    store = org_store
      .add("ai-flow#231", title: "Build node", parent: "plans#95", pull_request: pr("ai/231-build-node"))
      .add("ai-flow#252", title: "Executor port", parent: "plans#105", pull_request: pr("ai/252-port"))
    executor = FakePlanExecutor.new
    orchestrator, _events = build(store, executor, reach: true)

    When
    departures = orchestrator.departures(ref("plans#95"))
    orchestrator.reconcile(ref("plans#95"))

    Then
    departures == {}
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.bases] } == [[ref("ai-flow#253"), ["ai/231-build-node", "ai/252-port"]]]
  end

  test "--reach on a leaf runs its blockers first, each as a node of its own plan" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, _events = build(org_store(sub_plans_assigned: true), executor, reach: true)

    When
    pass = orchestrator.reconcile(ref("ai-flow#253"))

    Then "the leaf is a member beside its upstream; both blockers start, the leaf waits"
    pass.members == refs("ai-flow#253", "ai-flow#231", "ai-flow#252")
    dispatched_refs(executor) == refs("ai-flow#231", "ai-flow#252")
    pass.state(ref("ai-flow#253")) == State::Blocked
  end

  # plans#139, *driving is claiming* (dev#1296): a blocker the reach
  # follows into a plan nobody drives is claimed the moment the pass would
  # start it; one another identity drives is theirs — waited on, never
  # started here.
  test "--reach claims a blocker outside the subtree nobody drives as it starts it: assigned, read back onto the pass, dispatched with the login on its state" do
    Given "95 driven by this identity, 105 handed to nobody: its leaf would be ready and has no driver"
    issues = FakePlanIssues.new
    store = FakePlanStore.new
      .add("plans#95", title: "Carve ai-flow", assignees: DRIVEN)
      .add("plans#105", title: "The executor")
      .add("ai-flow#231", title: "Build node", parent: "plans#95")
      .add("ai-flow#253", title: "Drive", parent: "plans#95", blocked_by: ["ai-flow#231", "ai-flow#252"])
      .add("ai-flow#252", title: "Executor port", parent: "plans#105")
    executor = FakePlanExecutor.new
    orchestrator, events = build(store, executor, reach: true, claim: claim_through(issues))

    When
    departures = orchestrator.departures(ref("plans#95"))
    pass = orchestrator.reconcile(ref("plans#95"))

    Then "one claim, of the leaf; its state and dispatch carry this driver; the departure counted it as run there"
    issues.writes == [[:assign, "d3mlabs/ai-flow#252", DRIVER.login]]
    departures == { ref("plans#105") => departure(runs: refs("ai-flow#252")) }
    dispatched_refs(executor) == refs("ai-flow#231", "ai-flow#252")
    pass.state(ref("ai-flow#252")) == State::Ready
    pass.reach.driver_of(ref("ai-flow#252")) == DRIVER
    states_of(events).fetch("d3mlabs/ai-flow#252") == "running"
    claimed = events.find { |event| event.kind == "state" && event.fields.fetch("ref") == "d3mlabs/ai-flow#252" }
    claimed.fields.values_at("state", "driver", "external") == ["ready", DRIVER.login, true]
  end

  test "--reach never claims a blocker another identity drives: it is an external blocker the build waits on, its state naming them, and the departure says so" do
    Given "105 handed to alice"
    issues = FakePlanIssues.new
    store = FakePlanStore.new
      .add("plans#95", title: "Carve ai-flow", assignees: DRIVEN)
      .add("plans#105", title: "The executor", assignees: ["alice"])
      .add("ai-flow#231", title: "Build node", parent: "plans#95")
      .add("ai-flow#253", title: "Drive", parent: "plans#95", blocked_by: ["ai-flow#231", "ai-flow#252"])
      .add("ai-flow#252", title: "Executor port", parent: "plans#105")
    executor = FakePlanExecutor.new
    orchestrator, events = build(store, executor, reach: true, claim: claim_through(issues))

    When
    departures = orchestrator.departures(ref("plans#95"))
    pass = orchestrator.reconcile(ref("plans#95"))

    Then
    issues.writes == []
    departures == { ref("plans#105") => departure(waits_on: { ref("ai-flow#252") => Dev::Plan::DriverIdentity.new(login: "alice") }) }
    dispatched_refs(executor) == refs("ai-flow#231")
    pass.state(ref("ai-flow#252")) == State::Ready
    theirs = events.find { |event| event.kind == "state" && event.fields.fetch("ref") == "d3mlabs/ai-flow#252" }
    theirs.fields.values_at("state", "driver", "external", "reason") == ["ready", "alice", true, nil]
    waiting = events.find { |event| event.kind == "state" && event.fields.fetch("ref") == "d3mlabs/ai-flow#253" }
    waiting.fields.fetch("reason") == "blocked by d3mlabs/ai-flow#231 (ready), d3mlabs/ai-flow#252 (ready)"
  end

  test "a claim whose readback names another relay — one that claimed first — leaves the blocker theirs: ready with their login as its driver, never started here" do
    Given "carol's laptop drives 95; bob's claimed 252 between the read and the write, and GitHub lists the earlier assignee first"
    carol = Dev::Plan::DriverIdentity.new(login: "carol")
    issues = FakePlanIssues.new
    issues.seed_assignee(ref("ai-flow#252"), "bob")
    store = FakePlanStore.new
      .add("plans#95", title: "Carve ai-flow", assignees: ["carol"])
      .add("plans#105", title: "The executor")
      .add("ai-flow#231", title: "Build node", parent: "plans#95")
      .add("ai-flow#252", title: "Executor port", parent: "plans#105")
      .add("ai-flow#253", title: "Drive", parent: "plans#95", blocked_by: ["ai-flow#231", "ai-flow#252"])
    executor = FakePlanExecutor.new
    events = []
    orchestrator = Dev::Plan::Orchestrator.new(
      graph_reader: Dev::Plan::GraphReader.new(store: store), executor: executor, issues: issues, listener: ->(event) { events << event },
      driver: carol, runner: "local", watch_tick: TICK, reach: true, claim: claim_through(issues),
    )

    When
    pass = orchestrator.reconcile(ref("plans#95"))

    Then
    issues.writes == [[:assign, "d3mlabs/ai-flow#252", "carol"]]
    issues.assignees(ref("ai-flow#252")) == ["bob", "carol"]
    dispatched_refs(executor) == refs("ai-flow#231")
    pass.state(ref("ai-flow#252")) == State::Ready
    states_of(events).fetch("d3mlabs/ai-flow#252") == "ready"
    events.find { |event| event.kind == "state" && event.fields.fetch("ref") == "d3mlabs/ai-flow#252" }.fields.fetch("driver") == "bob"
  end

  test "without a claim to make — a dry or a bare driver — a blocker nobody drives stays ready with no driver, never started: #{label}" do
    Given
    store = FakePlanStore.new
      .add("plans#95", title: "Carve ai-flow", assignees: DRIVEN)
      .add("plans#105", title: "The executor")
      .add("ai-flow#231", title: "Build node", parent: "plans#95")
      .add("ai-flow#253", title: "Drive", parent: "plans#95", blocked_by: ["ai-flow#231", "ai-flow#252"])
      .add("ai-flow#252", title: "Executor port", parent: "plans#105")
    issues = FakePlanIssues.new
    executor = FakePlanExecutor.new
    orchestrator, _events = build(store, executor, **options.merge(claim: claim_through(issues)))

    When
    pass = orchestrator.reconcile(ref("plans#95"))

    Then
    issues.writes == []
    pass.state(ref("ai-flow#252")) == State::Ready
    pass.reach.driver_of(ref("ai-flow#252")).nil?
    dispatched_refs(executor) == dispatched.map { |text| ref(text) }

    Where
    label          | options                    | dispatched
    "dry --reach"  | { reach: true, dry: true } | []
    "a bare build" | { reach: false }           | ["ai-flow#231"]
  end

  test "under --reach a sub-plan blocker runs through its leaves, started here for their plan; the sub-plan itself is never a dispatch (plans#139)" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, events = build(sub_plan_blocker_store, executor, reach: true)

    When
    orchestrator.reconcile(ref("plans#105"))

    Then "one dispatch: 104's leaf, for 104, on no base — said as the leaf of its plan"
    executor.dispatches.map { |dispatch| [dispatch.plan, dispatch.node, dispatch.bases] } == [[ref("plans#104"), ref("dev#40"), []]]
    dispatch_event = events.find { |event| event.kind == "dispatch" }
    dispatch_event.fields.fetch("plan") == "d3mlabs/plans#104"
    dispatch_event.line(from: PLANS) == "{{v}} dispatched dev#40 of plans#104 — #{executor.dispatches.fetch(0).id}"
    inner = events.find { |event| event.kind == "state" && event.fields.fetch("ref") == "d3mlabs/dev#40" }
    inner.fields.fetch("plan") == "d3mlabs/plans#104"
    inner.fields.fetch("state") == "ready"
    states_of(events).fetch("d3mlabs/dev#40") == "running"
  end

  test "a bare build of a plan whose node waits on another plan leaves that plan alone: nothing of it starts, the dependent reads it ready (dev#1163)" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, events = build(sub_plan_blocker_store, executor)

    When
    pass = orchestrator.reconcile(ref("plans#105"))

    Then
    pass.members == refs("ai-flow#252")
    executor.dispatches.empty?
    states_of(events) == { "d3mlabs/ai-flow#252" => "blocked" }
    events.find { |event| event.kind == "state" }.fields.fetch("reason") == "blocked by d3mlabs/plans#104 (ready)"
  end

  test "a plan's pass starts the leaves of its sub-plans, every dispatch to the one node pool: there is no driver pool, since no driver is dispatched (plans#139)" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, _events = build(sub_plan_blocker_store, executor, runner: "ai-build")

    When
    orchestrator.reconcile(ref("plans#106"))

    Then "106's pass starts 104's leaf alone — 105's waits on 104 — for its plan, on the node pool"
    executor.dispatches.map { |dispatch| [dispatch.plan, dispatch.node, dispatch.runner] } == [[ref("plans#104"), ref("dev#40"), "ai-build"]]
  end

  test "the executor is asked about every leaf the reach loaded and never about a plan — the one driven, a sub-plan, one above: a plan has no run (plans#139)" do
    Given
    plan_executor = FakePlanExecutor.new
    leaf_executor = FakePlanExecutor.new
    sub_plan_executor = FakePlanExecutor.new
    plan_driver, _events = build(linear_store, plan_executor)
    leaf_driver, _events = build(linear_store, leaf_executor, reach: true)
    sub_plan_driver, _events = build(sub_plan_blocker_store, sub_plan_executor, reach: true)

    When
    plan_driver.reconcile(ref("plans#1"))
    leaf_driver.reconcile(ref("dev#11"))
    sub_plan_driver.reconcile(ref("plans#105"))

    Then "a plan's driver asks about its leaves; a leaf's about the leaf and its blocker; 105's about its leaf and 104's, never 104, 105 or 106"
    plan_executor.asked == [refs("dev#10", "dev#11")]
    leaf_executor.asked == [refs("dev#11", "dev#10")]
    sub_plan_executor.asked.fetch(0).sort_by(&:to_s) == refs("ai-flow#252", "dev#40").sort_by(&:to_s)
  end

  test "a held sub-plan blocker --reach enters is never started and never lifted: it and its nodes read held, the dependent waits" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, events = build(sub_plan_blocker_store(held: true), executor, reach: true)

    When
    orchestrator.reconcile(ref("plans#105"))

    Then
    executor.dispatches.empty?
    states_of(events) == { "d3mlabs/ai-flow#252" => "blocked", "d3mlabs/plans#104" => "held", "d3mlabs/dev#40" => "held" }
    events.find { |event| event.kind == "state" && event.fields.fetch("ref") == "d3mlabs/dev#40" }.fields.fetch("reason") == "held by its plan"
  end

  test "a node in a repo with no checkout here is a placeholder, never started; a sub-plan is no placeholder, since it never runs — its leaf in a repo with a checkout starts" do
    Given
    executor = FakePlanExecutor.new(unrunnable: ["d3mlabs/ai-flow", PLANS])
    orchestrator, events = build(sub_plan_blocker_store, executor, reach: true)

    When
    orchestrator.reconcile(ref("plans#105"))

    Then "252 waits behind its blocker; 104 reads off its leaf, which starts"
    states_of(events).fetch("d3mlabs/ai-flow#252") == "blocked"
    states_of(events).fetch("d3mlabs/plans#104") == "running"
    dispatched_refs(executor) == refs("dev#40")
  end

  test "an unblocked node in a repo with no checkout here reads placeholder and is never started" do
    Given "the sub-plan it waited on is done"
    store = sub_plan_blocker_store.add("plans#104", title: "The model", parent: "plans#106", closure: Dev::Plan::Closure::Completed)
    executor = FakePlanExecutor.new(unrunnable: ["d3mlabs/ai-flow"])
    orchestrator, events = build(store, executor)

    When
    tally = orchestrator.run(ref("plans#105"), watch: true)

    Then
    states_of(events).fetch("d3mlabs/ai-flow#252") == "placeholder"
    executor.dispatches.empty?
    tally.fields.except("plan").values.all?(&:empty?)
  end

  test "--dry derives and reports, starting nothing: one pass even when asked to watch" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, events = build(linear_store, executor, dry: true)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "nothing started, so nothing is said a second time: one state per node, the would-be dispatch, the tally"
    executor.dispatches.empty?
    kinds_of(events) == ["state", "state", "dispatch", "tally"]
    would = events.find { |event| event.kind == "dispatch" }
    would.fields.fetch("dry") == true
    would.fields.fetch("run").nil?
    would.line(from: "d3mlabs/dev") == "would dispatch dev#10 of plans#1"
    tally.fields.values_at("built", "failed").all?(&:empty?)
  end

  test "--model, the driver's run and the identity it drives as ride on every dispatch beside the requester (plans#139), the external one included" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, _events = build(org_store, executor, reach: true, model: "opus", driver_run: "https://github.com/d3mlabs/plans/actions/runs/7")

    When
    orchestrator.reconcile(ref("plans#95"))

    Then "a tree with no human assignee and no sender is requested by the driver itself"
    executor.dispatches.size == 2
    executor.dispatches.all? { |dispatch| dispatch.model == "opus" && dispatch.driver_run == "https://github.com/d3mlabs/plans/actions/runs/7" }
    executor.dispatches.all? { |dispatch| dispatch.requester == Requester.new(logins: DRIVEN) && dispatch.driver == DRIVER && dispatch.runner == "local" }
    executor.dispatches.all? { |dispatch| dispatch.inputs.fetch("driver") == "d3mlabs-buildhost" }
  end

  # dev#1298, plans#139's *three roles on a dispatch*: the requester is the
  # node's human assignees, else its plan's, else the ticking event's
  # sender, else the driver — derived per node from the reach; a machine
  # login is never one of the humans.
  test "a dispatch's requester is #{label}" do
    Given
    executor = FakePlanExecutor.new
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: plan_assignees)
      .add("dev#10", title: "Base", parent: "plans#1", assignees: node_assignees)
    orchestrator, _events = build(store, executor, sender: sender)

    When
    orchestrator.reconcile(ref("plans#1"))

    Then
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.requester] } == [[ref("dev#10"), Requester.new(logins: requester)]]

    Where
    label                                                                                     | plan_assignees              | node_assignees                     | sender             | requester
    "the node's human assignees, the driver set aside"                                        | DRIVEN                      | ["d3mlabs-buildhost", "pat", "al"] | "sam"              | ["pat", "al"]
    "the node's humans over its plan's"                                                       | ["d3mlabs-buildhost", "jp"] | ["d3mlabs-buildhost", "pat"]       | "sam"              | ["pat"]
    "its plan's human assignees when the node names none"                                     | ["d3mlabs-buildhost", "jp"] | []                                 | "sam"              | ["jp"]
    "its plan's humans when the node's is the driver alone"                                   | ["jp", "d3mlabs-buildhost"] | ["d3mlabs-buildhost"]              | "sam"              | ["jp"]
    "the ticking event's sender when no human is assigned"                                    | DRIVEN                      | []                                 | "sam"              | ["sam"]
    "the sender as sent, a bot's login included — its review is what `build-node` never asks" | DRIVEN                      | []                                 | "ai-flow-d3m[bot]" | ["ai-flow-d3m[bot]"]
    "the driver when there is no human and no sender"                                         | DRIVEN                      | ["d3mlabs-buildhost"]              | nil                | ["d3mlabs-buildhost"]
  end

  test "the stream is NDJSON: every event one line, each carrying the schema and its kind" do
    Given
    orchestrator, events = build(linear_store, FakePlanExecutor.new)

    When
    orchestrator.run(ref("plans#1"), watch: false)

    Then "the pass's findings first — the fixture's three opaque nodes — then its derivation"
    lines = events.map(&:json)
    lines.all? { |line| line.end_with?("\n") && line.count("\n") == 1 }
    parsed = lines.map { |line| JSON.parse(line) }
    parsed.all? { |object| object.fetch("schema") == "dev-plan-build/1" }
    parsed.map { |object| object.fetch("event") } == ["check", "check", "check", "state", "state", "dispatch", "state", "tally"]
    parsed = parsed.reject { |object| object.fetch("event") == "check" }
    parsed.fetch(0).keys == [
      "schema", "event", "ref", "plan", "title", "state", "glyph", "reason", "pr", "pull_request", "run", "external", "sub_plan", "nodes",
      "marks", "rework_requested", "rework", "driver",
    ]
    parsed.fetch(0).values_at("state", "glyph", "driver") == ["ready", "🟢", DRIVER.login]
    parsed.fetch(3).values_at("ref", "state", "glyph") == ["d3mlabs/dev#10", "running", "⏳"]
  end

  # A store that meters its reads as GitHubStore does (plans#136): every
  # fetch charged to the meter at one price, the hour counting down until
  # the test turns it (`renew`), as GitHub does at the reset.
  class MeteredPlanStore < FakePlanStore
    RESETS_AT = Time.utc(2026, 12, 29, 12, 22, 35)
    COST = 44
    # What a login's hour opens with.
    FULL_HOUR = 5000

    def initialize(meter, remaining:, resets_at: RESETS_AT)
      super()
      @meter = meter
      @remaining = remaining
      @resets_at = resets_at
    end

    def fetch(ref)
      plan = super
      @remaining -= COST
      @meter.record(cost: COST, remaining: @remaining, resets_at: @resets_at)
      plan
    end

    # The hour turned: the points whole again, the next reset an hour on.
    #
    # @return [MeteredPlanStore] self
    def renew
      @remaining = FULL_HOUR
      @resets_at += 3600
      self
    end
  end

  test "each pass says `budget` once, after its states — the pass's reads summed, the hour as the last answer said — and the next pass starts its sum over (plans#136)" do
    Given "a plan whose walk reads three plans a pass, over a metered store; two passes"
    meter = Dev::Plan::ReadMeter.new
    store = MeteredPlanStore.new(meter, remaining: 5000)
      .add("plans#106", title: "Plan the driver", assignees: DRIVEN)
      .add("plans#104", title: "The model", parent: "plans#106")
      .add("plans#105", title: "The executor", parent: "plans#106")
      .add("dev#40", title: "Model A", parent: "plans#104")
      .add("ai-flow#252", title: "Executor port", parent: "plans#105", blocked_by: ["plans#104"])
    orchestrator, events = build(store, FakePlanExecutor.new, meter: meter)

    When
    orchestrator.reconcile(ref("plans#106"))
    first_pass = events.size
    orchestrator.reconcile(ref("plans#106"))

    Then "one budget a pass, the last event of each; three reads of 44 each pass, the remaining counting down"
    budgets = events.select { |event| event.kind == "budget" }
    budgets.size == 2
    events.fetch(first_pass - 1).equal?(budgets.fetch(0))
    events.last.equal?(budgets.fetch(1))
    budgets.map(&:fields) == [
      { "plan" => "d3mlabs/plans#106", "cost" => 132, "remaining" => 4868, "resets_at" => "2026-12-29T12:22:35Z" },
      { "plan" => "d3mlabs/plans#106", "cost" => 132, "remaining" => 4736, "resets_at" => "2026-12-29T12:22:35Z" },
    ]
    budgets.fetch(1).line(from: PLANS) == "{{i}} budget 4,736 left · this pass 132 · resets #{MeteredPlanStore::RESETS_AT.getlocal.strftime("%H:%M")}"
  end

  test "under watch the budget is said every pass, before the tally; a store that meters nothing says none" do
    Given "a metered one-node plan whose pass ends at the first wait, a minute before the reset so its remainder affords the tick, and the plain fake store"
    meter = Dev::Plan::ReadMeter.new
    store = MeteredPlanStore.new(meter, remaining: 5000).add("plans#1", title: "Plan", assignees: DRIVEN).add("dev#10", title: "Base", parent: "plans#1")
    executor = FakePlanExecutor.new.finish(ref("dev#10")) { store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base")) }
    metered, metered_events = build(store, executor, meter: meter, clock: -> { MeteredPlanStore::RESETS_AT - 60 })
    unmetered, unmetered_events = build(linear_store, FakePlanExecutor.new)

    When
    metered.run(ref("plans#1"), watch: true)
    unmetered.run(ref("plans#1"), watch: false)

    Then
    kinds_of(metered_events) == ["state", "dispatch", "state", "budget", "state", "budget", "tally"]
    metered_events.select { |event| event.kind == "budget" }.map { |event| event.fields.values_at("cost", "remaining") } == [[44, 4956], [44, 4912]]
    unmetered_events.none? { |event| event.kind == "budget" }
  end

  test "each pass hands its reach to the refresh as it ends, after the pass's events — the reach the pass derived from, passes apart; a driver built without one leaves nothing (plans#137)" do
    Given "a two-pass build whose store moves between the passes, and a refresh that keeps each reach and how many events had been said by then"
    store = linear_store
    executor = FakePlanExecutor.new
      .finish(ref("dev#10")) { store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base", merged: true)) }
      .finish(ref("dev#11")) { store.add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"], closure: Dev::Plan::Closure::Completed) }
    refreshed = []
    events = []
    orchestrator = Dev::Plan::Orchestrator.new(
      graph_reader: Dev::Plan::GraphReader.new(store: store), executor: executor, issues: FakePlanIssues.new, listener: ->(event) { events << event },
      driver: DRIVER, runner: "local", watch_tick: TICK, refresh: ->(reach) { refreshed << [reach, events.size] },
    )
    bare, bare_events = build(linear_store, FakePlanExecutor.new)

    When
    orchestrator.run(ref("plans#1"), watch: true)
    bare.reconcile(ref("plans#1"))

    Then "three passes, three reaches: each is what that pass read, handed after every event of the pass — its findings included: three opaque nodes, " \
         "then the closed node without a PR — and before the next pass's first"
    refreshed.size == 3
    refreshed.map { |reach, _at| reach.node(ref("dev#10")).pull_request&.merged? } == [nil, true, true]
    refreshed.map { |reach, _at| reach.node(ref("dev#11")).open? } == [true, true, false]
    refreshed.map { |_reach, at| at } == [7, 14, 20]
    events.map(&:kind).count("check") == 10
    kinds_of(events) == ["state", "state", "dispatch", "state", "state", "state", "dispatch", "state", "state", "state", "tally"]
    kinds_of(bare_events) == ["state", "state", "dispatch", "state"]
  end

  # plans#136, *pacing moves the next pass, never changes the pass*: the
  # tick the loop would wait — normal, or idle-stretched — is stretched
  # to what the hour's remainder affords at this pass's cost, a fifth
  # kept back, never past the reset, and is the loop's own again once the
  # hour turns. The clock advances by each wait, as a real one would.
  test "the tick is paced to the remainder — said as `paced` with the tick and the reset — the idle stretch kept when it already fits, cut to the reset, and normal again once the hour turns (plans#136)" do
    Given "an hour with 300 points and ten minutes left over a one-node plan at 44 a pass; five idle ticks, the hour turning at the fifth; the pass ends at the sixth"
    clock = FakeClock.new(T0)
    meter = Dev::Plan::ReadMeter.new
    store = MeteredPlanStore.new(meter, remaining: 300, resets_at: T0 + 600).add("plans#1", title: "Plan", assignees: DRIVEN).add("dev#10", title: "Base", parent: "plans#1")
    executor = FakePlanExecutor.new
      .tick.tick.tick.tick
      .tick { store.renew }
      .finish(ref("dev#10")) { store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base")) }
    executor.define_singleton_method(:wait) do |timeout:, woken: nil|
      clock.advance(timeout)
      super(timeout:, woken:)
    end
    orchestrator, events = build(store, executor, meter: meter, clock: clock.to_proc)

    When
    tally = orchestrator.run(ref("plans#1"), watch: true)

    Then "256 left affords 4 passes of the 600 s: 150; 212 left, 3 of 450 s: 150; 168 left, 3 of 300 s: 100 over the 60 s idle tick; " \
         "124 left affords the 120 s idle tick's one pass; the 240 s idle tick is cut to the 80 s left; the new hour affords the 240 s idle tick"
    executor.waits == [150, 150, 100, 120, 80, 240]
    paced = events.select { |event| event.kind == "paced" }
    paced.map(&:fields) == [
      { "plan" => "d3mlabs/plans#1", "tick" => 150, "resets_at" => "2026-12-28T11:40:00Z" },
      { "plan" => "d3mlabs/plans#1", "tick" => 150, "resets_at" => "2026-12-28T11:40:00Z" },
      { "plan" => "d3mlabs/plans#1", "tick" => 100, "resets_at" => "2026-12-28T11:40:00Z" },
    ]
    paced.fetch(0).line(from: PLANS) == "{{i}} paced 2 m 30 s — until the reset at #{(T0 + 600).getlocal.strftime("%H:%M")}"
    kinds_of(events).first(5) == ["state", "dispatch", "state", "budget", "paced"]
    kinds_of(events).each_cons(2).none? { |before, after| after == "paced" && before != "budget" }
    events.select { |event| event.kind == "budget" }.map { |event| event.fields.fetch("remaining") } == [256, 212, 168, 124, 80, 4956, 4912]
    tally.refs(State::Built) == refs("dev#10")
    events.last.equal?(tally)
  end

  test "a pass under pacing derives the same states as one without: pacing moves the next pass and never thins its read (plans#136)" do
    Given "the linear plan twice — over a metered store whose hour has 300 points left, and over the plain one — each pass ending with its PR"
    clock = FakeClock.new(T0)
    meter = Dev::Plan::ReadMeter.new
    paced_store = MeteredPlanStore.new(meter, remaining: 300, resets_at: T0 + 3600)
      .add("plans#1", title: "Plan", assignees: DRIVEN)
      .add("dev#10", title: "Base", parent: "plans#1")
      .add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"])
    plain_store = linear_store
    script = lambda do |store|
      FakePlanExecutor.new
        .finish(ref("dev#10")) { store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base")) }
        .finish(ref("dev#11")) do
          store.add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"], pull_request: pr("ai/11-dep"))
        end
    end
    paced_executor = script.call(paced_store)
    plain_executor = script.call(plain_store)
    paced, paced_events = build(paced_store, paced_executor, meter: meter, clock: clock.to_proc)
    plain, plain_events = build(plain_store, plain_executor)
    states = ->(events) { events.select { |event| event.kind == "state" }.map { |event| event.fields.values_at("ref", "state", "glyph", "pr", "reason") } }

    When
    paced_tally = paced.run(ref("plans#1"), watch: true)
    plain_tally = plain.run(ref("plans#1"), watch: true)

    Then "every state said, in order, is the same; the paced driver waited longer to say it, and said so"
    states.call(paced_events) == states.call(plain_events)
    paced_tally.fields == plain_tally.fields
    paced_executor.waits == [900, 1200]
    plain_executor.waits == [TICK, TICK]
    paced_events.select { |event| event.kind == "paced" }.map { |event| event.fields.fetch("tick") } == [900, 1200]
    plain_events.none? { |event| event.kind == "paced" }
  end

  # plans#128 (dev#1351): a hand's rework is the `rework` label on the
  # node; the driver reads it off the node per pass and lifts it as it
  # dispatches.
  REWORK = Dev::Plan::Node::REWORK_LABEL

  # A local driver's record under `dir` — what a `BoardActs` wakes and an
  # orchestrator reads its flag and wake from.
  def record_in(dir, id: "20261230T100000Z-0001")
    driver = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("plans#1"), pid: Process.pid, command: "dev plan open #{PLANS}#1 --local", started_at: Time.now, checkout: Pathname(dir), local: true,
    )
    Dev::Plan::BuildRecords.new(root: Pathname(dir) / "builds").create(id: id, driver: driver)
  end

  # dev#10 built on a PR in the standing given, dev#11 waiting on it; the
  # node carrying the labels given.
  def built_store(pull_request, labels: [])
    linear_store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pull_request, labels: labels)
  end

  # The store over the issues fake's labels: what one actor writes there,
  # the store's next fetch reads (the forge is one).
  def labelled_store(pull_request, issues, labels: [])
    labels.each { |name| issues.seed_label(ref("dev#10"), name) }
    built_store(pull_request).labels_from(issues)
  end

  def rework_events(events)
    events.select { |event| event.kind == "rework" }.map(&:fields)
  end

  def label_writes(issues)
    issues.writes.select { |write| [:add_labels, :remove_label].include?(write.first) }
  end

  test "a built node whose PR is #{label} and carries the `rework` label derives rework and is dispatched as one, the label lifted before the executor is asked; without the label it stays built" do
    Given
    red = pr("ai/10-base", mergeable: mergeable, checks: checks)
    without, without_events = build(built_store(red), FakePlanExecutor.new)
    issues = FakePlanIssues.new
    executor = FakePlanExecutor.new
    # What the node's labels read as the executor is asked: the lift comes first.
    labels_at_dispatch = []
    executor.define_singleton_method(:dispatch) do |dispatch|
      labels_at_dispatch << issues.labels(dispatch.node)
      super(dispatch)
    end
    with, with_events = build(labelled_store(red, issues, labels: [REWORK]), executor, issues: issues)

    When
    without.reconcile(ref("plans#1"))
    pass = with.reconcile(ref("plans#1"))

    Then "nothing without the label; the rework dispatched with it, once, the label gone before the dispatch"
    without_events.none? { |event| event.kind == "dispatch" }
    states(without_events, "dev#10").values_at("state", "rework_requested", "marks") == ["built", false, []]
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.rework, dispatch.bases] } == [[ref("dev#10"), true, []]]
    pass.state(ref("dev#10")) == State::Rework
    states(with_events, "dev#10").values_at("state", "glyph", "reason", "rework_requested", "marks", "rework") == ["rework", "🔁", "rework asked", true, [REWORK], nil]
    labels_at_dispatch == [[]]
    issues.labels(ref("dev#10")) == []
    label_writes(issues) == [[:remove_label, "d3mlabs/dev#10", REWORK]]
    rework_events(with_events) == []

    Where
    label          | mergeable                                         | checks
    "conflicting"  | Dev::Plan::PullRequest::Mergeability::Conflicting | Dev::Plan::PullRequest::Checks::Success
    "red"          | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Failure
  end

  test "a label put on a node by one BoardActs is dispatched by an orchestrator over a different record, once, the node carrying no label after" do
    Given "the board's acts over one record, the driver over another, one forge behind both"
    dir = Dir.mktmpdir("dev-plan-orch-")
    board_record = record_in(dir, id: "20261230T100000Z-0001")
    driver_record = record_in(dir, id: "20261230T110000Z-0002")
    issues = FakePlanIssues.new
    red = pr("ai/10-base", checks: Dev::Plan::PullRequest::Checks::Failure)
    store = labelled_store(red, issues)
    acts = Dev::Plan::BoardActs.new(store: store, issues: issues)
    executor = FakePlanExecutor.new
    orchestrator, events = build(store, executor, issues: issues, paused: -> { driver_record.paused? }, wake: -> { driver_record.woken_at })

    When
    asked = acts.rework(ref("dev#10"), record: board_record)
    first = orchestrator.reconcile(ref("plans#1"))
    second = orchestrator.reconcile(ref("plans#1"))

    Then "the ask is the label; the first pass dispatches the rework and lifts it; the second reads the pass in flight and starts nothing"
    asked.is_a?(Dev::Plan::BoardActs::Acted) && asked.written
    first.state(ref("dev#10")) == State::Rework
    second.state(ref("dev#10")) == State::Running
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.rework] } == [[ref("dev#10"), true]]
    issues.labels(ref("dev#10")) == []
    label_writes(issues) == [[:add_labels, "d3mlabs/dev#10", [REWORK]], [:remove_label, "d3mlabs/dev#10", REWORK]]
    # The first pass's state before the dispatch, its state after it — the label already gone, the run in flight — and the second pass's.
    events.select { |event| event.kind == "state" && event.fields.fetch("ref") == "d3mlabs/dev#10" }.map { |event| event.fields.values_at("state", "rework_requested") } ==
      [["rework", true], ["running", false], ["running", false]]
    board_record.woken_at.is_a?(Time) && driver_record.woken_at.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a `rework` label on a built node whose PR is #{label} is lifted undispatched and said on the stream: one ask is one pass or none" do
    Given
    issues = FakePlanIssues.new
    base = pr("ai/10-base", mergeable: mergeable, checks: checks, merged: merged, labels: labels)
    executor = FakePlanExecutor.new
    orchestrator, events = build(labelled_store(base, issues, labels: [REWORK]), executor, issues: issues)

    When
    orchestrator.reconcile(ref("plans#1"))

    Then "the base is not dispatched (its dependent may be, as a base's is); the label is gone and said"
    !dispatched_refs(executor).include?(ref("dev#10"))
    issues.labels(ref("dev#10")) == []
    label_writes(issues) == [[:remove_label, "d3mlabs/dev#10", REWORK]]
    rework_events(events) == [{ "ref" => "d3mlabs/dev#10", "plan" => "#{PLANS}#1", "dropped" => true, "pr" => merged ? nil : base.url, "standing" => standing }]
    events.find { |event| event.kind == "rework" }.line(from: "d3mlabs/dev") ==
      "{{i}} rework of dev#10 dropped — #{merged ? "it has no open PR" : "its PR is #{standing} — #{base.url}"}"
    states(events, "dev#10").values_at("rework_requested", "marks") == [false, []]
    # The drop is said before the states: the stream's rows already read without the ask.
    events.index { |event| event.kind == "rework" } < events.index { |event| event.kind == "state" }

    Where
    label       | mergeable                                         | checks                                  | merged | labels                                          | standing
    "mergeable" | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Success | false  | []                                              | "mergeable"
    "pending"   | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Pending | false  | []                                              | "pending"
    "a patch"   | Dev::Plan::PullRequest::Mergeability::Conflicting | Dev::Plan::PullRequest::Checks::Success | false  | [Dev::Plan::PullRequest::WORKFLOWS_PATCH_LABEL] | "patch"
    "merged"    | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Success | true   | []                                              | nil
  end

  test "a `rework` label on a ready node — one with no PR — is lifted the same: there is nothing to rework" do
    Given
    issues = FakePlanIssues.new
    issues.seed_label(ref("dev#10"), REWORK)
    executor = FakePlanExecutor.new
    orchestrator, events = build(linear_store.labels_from(issues), executor, issues: issues)

    When
    orchestrator.reconcile(ref("plans#1"))

    Then "the node runs as a ready node does, not as a rework; the label is gone and said"
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.rework] } == [[ref("dev#10"), false]]
    issues.labels(ref("dev#10")) == []
    rework_events(events).map { |fields| fields.values_at("ref", "pr") } == [["d3mlabs/dev#10", nil]]
  end

  test "a `rework` label on a built node whose pass is in flight waits: not dispatched again, not lifted, said on its state" do
    Given "the rework's own run still in flight in the executor"
    issues = FakePlanIssues.new
    red = pr("ai/10-base", checks: Dev::Plan::PullRequest::Checks::Failure)
    executor = FakePlanExecutor.new.seed(ref("dev#10"), run_of(Run::Status::InProgress))
    orchestrator, events = build(labelled_store(red, issues, labels: [REWORK]), executor, issues: issues)

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then
    pass.state(ref("dev#10")) == State::Running
    executor.dispatches.empty?
    issues.labels(ref("dev#10")) == [REWORK]
    rework_events(events) == []
    states(events, "dev#10").values_at("state", "rework_requested") == ["running", true]
  end

  test "a paused driver neither dispatches nor lifts the label: the pass derives and reports rework, the label kept for the next" do
    Given
    issues = FakePlanIssues.new
    red = pr("ai/10-base", checks: Dev::Plan::PullRequest::Checks::Failure)
    executor = FakePlanExecutor.new
    orchestrator, events = build(labelled_store(red, issues, labels: [REWORK]), executor, issues: issues, paused: -> { true })

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then
    pass.state(ref("dev#10")) == State::Rework
    executor.dispatches.empty?
    issues.labels(ref("dev#10")) == [REWORK]
    issues.writes.empty?
    rework_events(events) == []
  end

  test "a dry pass would dispatch the rework and lifts nothing: it changes nothing" do
    Given
    issues = FakePlanIssues.new
    red = pr("ai/10-base", mergeable: Dev::Plan::PullRequest::Mergeability::Conflicting)
    executor = FakePlanExecutor.new
    orchestrator, events = build(labelled_store(red, issues, labels: [REWORK]), executor, issues: issues, dry: true)

    When
    orchestrator.reconcile(ref("plans#1"))

    Then
    executor.dispatches.empty?
    issues.labels(ref("dev#10")) == [REWORK]
    issues.writes.empty?
    events.find { |event| event.kind == "dispatch" }.line(from: "d3mlabs/dev") == "would dispatch dev#10 of plans#1"
  end

  test "the label wins over the node's other marks: a held or failed node carrying it is reworked, the hand being the reset" do
    Given
    issues = FakePlanIssues.new
    red = pr("ai/10-base", checks: Dev::Plan::PullRequest::Checks::Failure)
    executor = FakePlanExecutor.new
    orchestrator, events = build(labelled_store(red, issues, labels: [mark, REWORK]), executor, issues: issues)

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then
    pass.state(ref("dev#10")) == State::Rework
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.rework] } == [[ref("dev#10"), true]]
    issues.labels(ref("dev#10")) == [mark]
    states(events, "dev#10").fetch("marks") == [mark, REWORK]

    Where
    mark
    Dev::Plan::Node::HELD_LABEL
    Dev::Plan::Node::FAILED_LABEL
  end

  test "a second driver's lift finds the label gone and says nothing: the port's refusal of the removal is answered by the labels read back, and the pass dispatches" do
    Given "a store that read the label before the other driver lifted it; a port that refuses to remove what is not there"
    issues = FakeLabelStore.new.refuse!
    red = pr("ai/10-base", checks: Dev::Plan::PullRequest::Checks::Failure)
    executor = FakePlanExecutor.new
    orchestrator, events = build(built_store(red, labels: [REWORK]), executor, issues: issues)

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then
    pass.state(ref("dev#10")) == State::Rework
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.rework] } == [[ref("dev#10"), true]]
    issues.writes.empty?
    events.none? { |event| event.kind == "rework" }
  end

  test "a label still on the node after the lift stops the driver: `ReworkLabelError`, nothing dispatched — #{label}" do
    Given "a port whose removal changes nothing"
    issues = FakeLabelStore.new.seed(ref("dev#10"), REWORK).stick!
    pull_request = pr("ai/10-base", checks: checks)
    executor = FakePlanExecutor.new
    orchestrator, _events = build(built_store(pull_request, labels: [REWORK]), executor, issues: issues)

    When
    error = assert_raises(Dev::Plan::Orchestrator::ReworkLabelError) { orchestrator.reconcile(ref("plans#1")) }

    Then
    error.message == "d3mlabs/dev#10 still carries `rework` after the driver lifted it"
    executor.dispatches.empty?

    Where
    label                               | checks
    "at the rework's dispatch"          | Dev::Plan::PullRequest::Checks::Failure
    "at a stale label's drop"           | Dev::Plan::PullRequest::Checks::Success
  end

  test "a driver without the rule is still the label's: a built node on a red PR stays built without it, the state saying no ask" do
    Given
    red = pr("ai/10-base", checks: Dev::Plan::PullRequest::Checks::Failure)
    executor = FakePlanExecutor.new
    orchestrator, events = build(built_store(red), executor)

    When
    orchestrator.reconcile(ref("plans#1"))

    Then
    executor.dispatches.empty?
    states(events, "dev#10").values_at("rework_requested", "marks") == [false, []]
  end

  # dev#1338 (plans#128's phase 1): under the rule, a built node whose PR
  # is 💥/❌ derives `rework` and is dispatched as a `ready` one is, its
  # pass the `--rework` one, counted on the PR before it dispatches;
  # the cap spent is said on the PR once and the node stays built; a
  # hand's commit on the branch leaves it theirs. The rule's identity is
  # the driver's login, what a pass's `Driver` trailer names (dev#1298).
  OWN_PASS = Dev::Plan::HeadCommit.new(author: DRIVER.login, pass: true)
  RED_URL = "https://github.com/d3mlabs/dev/pull/110"

  # dev#10's ❌ PR with the rework facts the store reads: the head commit and the count.
  def red_pr(head_commit: OWN_PASS, rework: nil, mergeable: Dev::Plan::PullRequest::Mergeability::Mergeable)
    PlanPullRequests.pull_request(
      url: RED_URL, head: "ai/10-base", mergeable: mergeable, checks: Dev::Plan::PullRequest::Checks::Failure, head_commit: head_commit,
      rework: rework,
    )
  end

  # The count comment as a previous pass left it on dev#10's PR, seeded
  # on the issues and read back as the store would read it.
  def seeded_count(issues, passes:, spent: false)
    issues.seed_comment(ref("dev#110"), "#{Dev::Plan::ReworkCount.marker(passes: passes, spent: spent)}\n🔁 rework #{passes}")
    Dev::Plan::ReworkCount.find(issues.comments(ref("dev#110")))
  end

  # The orchestrator options a local driver hands: the rule, and a ledger over the issues given.
  def ruled(issues, cap: 2)
    { rework_rule: Dev::Plan::ReworkRule.new(cap: cap, identity: DRIVER.login), rework_ledger: Dev::Plan::ReworkLedger.new(issues: issues) }
  end

  test "under the rule, a built node whose PR is ❌ and the driver's derives rework and is dispatched as one — the count written on the PR before the dispatch, #{label}" do
    Given
    issues = FakePlanIssues.new
    pull_request = red_pr(rework: passes && seeded_count(issues, passes: passes))
    executor = FakePlanExecutor.new
    orchestrator, events = build(built_store(pull_request), executor, **ruled(issues))

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then "the state said rework with the verdict; the dispatch is a rework; the comment counts one more pass"
    pass.state(ref("dev#10")) == State::Rework
    states(events, "dev#10").values_at("state", "glyph", "reason", "rework") ==
      ["rework", "🔁", "rework #{(passes || 0) + 1} of 2 — PR ❌ red", { "outcome" => "due", "passes" => passes || 0, "cap" => 2, "author" => nil }]
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.rework, dispatch.requester] } == [[ref("dev#10"), true, Requester.new(logins: DRIVEN)]]
    count = Dev::Plan::ReworkCount.find(issues.comments(pull_request.ref))
    count.passes == (passes || 0) + 1
    !count.spent?
    issues.comments(pull_request.ref).size == 1
    issues.comments(pull_request.ref).fetch(0).body.include?("🔁 rework #{(passes || 0) + 1} of 2 — `dev plan build-node --rework` on this ❌ red PR (checks failed).")
    issues.comments(pull_request.ref).fetch(0).body.include?("`dev plan resume d3mlabs/dev#10` resets the count.")
    # The dependent waits on the rework, the state named.
    states(events, "dev#11").values_at("state", "reason") == ["blocked", "blocked by d3mlabs/dev#10 (rework, PR checks failed — #{RED_URL})"]

    Where
    label                                 | passes
    "the first pass posts the comment"    | nil
    "the second edits it"                 | 1
  end

  test "the count is written before the executor is asked: an executor that refuses leaves the pass counted, the count the fact of the attempt" do
    Given "an executor whose dispatch raises"
    issues = FakePlanIssues.new
    executor = FakePlanExecutor.new
    executor.define_singleton_method(:dispatch) { |_dispatch| raise Dev::Plan::InProcessExecutor::NoCheckoutError, "the pool is gone" }
    orchestrator, _events = build(built_store(red_pr), executor, **ruled(issues))

    When
    error = assert_raises(Dev::Plan::InProcessExecutor::NoCheckoutError) { orchestrator.reconcile(ref("plans#1")) }

    Then
    error.message == "the pool is gone"
    Dev::Plan::ReworkCount.find(issues.comments(ref("dev#110"))).passes == 1
  end

  test "the cap spent: the node stays built with the verdict as its reason, nothing is dispatched, and the PR's comment says it once — #{label}" do
    Given
    issues = FakePlanIssues.new
    pull_request = red_pr(rework: seeded_count(issues, passes: 2, spent: marked), mergeable: Dev::Plan::PullRequest::Mergeability::Conflicting)
    executor = FakePlanExecutor.new
    orchestrator, events = build(built_store(pull_request), executor, **ruled(issues))

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then
    pass.state(ref("dev#10")) == State::Built
    states(events, "dev#10").values_at("state", "reason", "rework") ==
      ["built", "rework cap spent — 2 of 2, PR still 💥 conflicting", { "outcome" => "spent", "passes" => 2, "cap" => 2, "author" => nil }]
    executor.dispatches.empty?
    issues.comments(pull_request.ref).size == 1
    Dev::Plan::ReworkCount.find(issues.comments(pull_request.ref)) == Dev::Plan::ReworkCount.new(passes: 2, spent: true, comment_id: 1, comment_url: issues.comments(pull_request.ref).fetch(0).url)
    issues.comments(pull_request.ref).fetch(0).body.include?("rework cap spent — 2 of 2 passes, the PR still 💥 conflicting (conflicting and checks failed).") == !marked
    issues.comments(pull_request.ref).fetch(0).body.include?("`dev plan resume d3mlabs/dev#10` resets the count, `dev plan rework d3mlabs/dev#10` asks one more pass.") == !marked
    issues.writes.size == (marked ? 0 : 1)

    Where
    label                          | marked
    "the comment not yet marked"   | false
    "the comment already marked"   | true
  end

  test "a commit by anyone else on the branch — #{label} — leaves the node built, `taken by` its reason, nothing dispatched and nothing written" do
    Given
    issues = FakePlanIssues.new
    executor = FakePlanExecutor.new
    orchestrator, events = build(built_store(red_pr(head_commit: head_commit)), executor, **ruled(issues))

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then
    pass.state(ref("dev#10")) == State::Built
    states(events, "dev#10").values_at("state", "reason", "rework") == ["built", "taken by `#{author}`", { "outcome" => "taken", "passes" => 0, "cap" => 2, "author" => author }]
    executor.dispatches.empty?
    issues.writes.empty?

    Where
    label                             | head_commit                                                  | author
    "a hand's"                        | Dev::Plan::HeadCommit.new(author: "pathand", pass: false)    | "pathand"
    "the requester's own hand"        | Dev::Plan::HeadCommit.new(author: "pat", pass: false)        | "pat"
    "a hand under the driver's login" | Dev::Plan::HeadCommit.new(author: DRIVER.login, pass: false) | "d3mlabs-buildhost"
    "another driver's pass"           | Dev::Plan::HeadCommit.new(author: "other", pass: true)       | "other"
  end

  test "a hand's `rework` label on a built node whose cap is spent dispatches one more rework pass, counted past the cap, the label lifted: the ask is ahead of the rule" do
    Given
    issues = FakePlanIssues.new
    pull_request = red_pr(rework: seeded_count(issues, passes: 2, spent: true))
    executor = FakePlanExecutor.new
    orchestrator, events = build(labelled_store(pull_request, issues, labels: [REWORK]), executor, issues: issues, **ruled(issues))

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then
    pass.state(ref("dev#10")) == State::Rework
    states(events, "dev#10").values_at("reason", "rework_requested", "rework") == ["rework asked", true, nil]
    executor.dispatches.map { |dispatch| [dispatch.node, dispatch.rework] } == [[ref("dev#10"), true]]
    issues.labels(ref("dev#10")) == []
    Dev::Plan::ReworkCount.find(issues.comments(pull_request.ref)) == Dev::Plan::ReworkCount.new(passes: 3, spent: false, comment_id: 1, comment_url: issues.comments(pull_request.ref).fetch(0).url)
  end

  test "a rework pass in flight is the run's state: nothing dispatched again, nothing counted" do
    Given
    issues = FakePlanIssues.new
    executor = FakePlanExecutor.new.seed(ref("dev#10"), run_of(Run::Status::InProgress))
    orchestrator, events = build(built_store(red_pr), executor, **ruled(issues))

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then
    pass.state(ref("dev#10")) == State::Running
    states(events, "dev#10").fetch("rework").nil?
    executor.dispatches.empty?
    issues.writes.empty?
  end

  test "#{label} dispatches no rework and writes nothing: a ❌ PR of the driver's own derives #{expected.serialize}" do
    Given
    issues = FakePlanIssues.new
    executor = FakePlanExecutor.new
    options = ruled ? { paused: -> { true } }.merge(ruled(issues)) : {}
    orchestrator, events = build(built_store(red_pr), executor, **options)

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then
    pass.state(ref("dev#10")) == expected
    executor.dispatches.empty?
    issues.writes.empty?
    states(events, "dev#10").fetch("rework").nil? == !ruled

    Where
    label                        | ruled | expected
    "a driver without the rule"  | false | State::Built
    "a paused driver"            | true  | State::Rework
  end

  test "a dry pass says what it would dispatch and counts nothing on the PR" do
    Given
    issues = FakePlanIssues.new
    executor = FakePlanExecutor.new
    orchestrator, events = build(built_store(red_pr), executor, dry: true, **ruled(issues))

    When
    orchestrator.reconcile(ref("plans#1"))

    Then
    executor.dispatches.empty?
    issues.writes.empty?
    events.find { |event| event.kind == "dispatch" }.line(from: "d3mlabs/dev") == "would dispatch dev#10 of plans#1"
  end

  test "a sub-plan with a rework node derives rework, and the one driver of the tree reworks the node itself (plans#139): the leaf's rework dispatched for the sub-plan, the count written on its PR" do
    Given
    issues = FakePlanIssues.new
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: DRIVEN)
      .add("plans#2", title: "Sub-plan", parent: "plans#1")
      .add("dev#10", title: "Base", parent: "plans#2", pull_request: red_pr)
    executor = FakePlanExecutor.new
    orchestrator, _events = build(store, executor, **ruled(issues))

    When
    pass = orchestrator.reconcile(ref("plans#1"))

    Then
    pass.state(ref("plans#2")) == State::Rework
    pass.state(ref("dev#10")) == State::Rework
    executor.dispatches.map { |dispatch| [dispatch.plan, dispatch.node, dispatch.rework] } == [[ref("plans#2"), ref("dev#10"), true]]
    Dev::Plan::ReworkCount.find(issues.comments(ref("dev#110"))).passes == 1
  end

  # The state event of the node on the stream, its fields.
  def states(events, text)
    events.find { |event| event.kind == "state" && event.fields.fetch("ref") == ref(text).to_s }.fields
  end

  # --- handle / affected_plans / Reconcile (plans#121; dev#1305) ---

  # The org store with a second plan rooted in another repo: dev#500's
  # node dev#501 waits on ai-flow#231, a node of plans#95 under plans#106.
  def two_repo_store
    org_store
      .add("dev#500", title: "A dev plan", assignees: DRIVEN)
      .add("dev#501", title: "Adopt the node", parent: "dev#500", blocked_by: ["ai-flow#231"])
      .add("dev#502", title: "Unrelated", parent: "dev#500")
  end

  # The linear plan with its base done: the dependent is ready.
  def base_done_store(root_labels: [], root_assignees: DRIVEN)
    FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: root_assignees, labels: root_labels)
      .add("dev#10", title: "Base", parent: "plans#1", closure: Dev::Plan::Closure::Completed)
      .add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"])
  end

  test "affected_plans of a node event is the root of the node's chain and the root of every plan with a node waiting on it — two plans in two repos" do
    Given
    orchestrator, _events = build(two_repo_store, FakePlanExecutor.new)

    Expect "ai-flow#231's own plan first, then the dev plan whose node waits on it; a node nothing waits on names its own plan alone"
    orchestrator.affected_plans(Event::NodeClosed.new(node_ref: ref("ai-flow#231"))) == refs("plans#106", "dev#500")
    orchestrator.affected_plans(Event::PullRequestOpened.new(node_ref: ref("dev#502"))) == refs("dev#500")
    orchestrator.affected_plans(Event::RunFinished.new(node_ref: ref("ai-flow#252"), dispatch_id: "d1", conclusion: Run::Outcome::Success)) == refs("plans#106")
  end

  test "affected_plans of a Reconcile is every active plan of the repo for this identity: open, assigned to it, not held" do
    Given "five open plans: one active, one held, one another's, one nobody's; and a closed one"
    store = FakePlanStore.new
      .add("plans#1", title: "Active", assignees: DRIVEN)
      .add("plans#2", title: "Held", assignees: DRIVEN, labels: ["held"])
      .add("plans#3", title: "Alice's", assignees: ["alice"])
      .add("plans#4", title: "Nobody's")
      .add("plans#5", title: "Shipped", assignees: DRIVEN, closure: Dev::Plan::Closure::Completed)
      .add("plans#6", title: "Active too", assignees: ["alice", *DRIVEN])
    orchestrator, _events = build(store, FakePlanExecutor.new)

    Expect "the build user among a plan's assignees is its driver, humans beside it notwithstanding (plans#139)"
    orchestrator.affected_plans(Event::Reconcile.new(owner_repo: PLANS)) == refs("plans#1", "plans#6")
    orchestrator.affected_plans(Event::Reconcile.new(owner_repo: "d3mlabs/dev")) == []
  end

  test "handle derives the event's node, its plan chain and what they block, says those states alone, and dispatches what became ready" do
    Given "the org plan: ai-flow#231 closed by hand, its sibling 253 waiting on it and on 252"
    store = org_store.add("ai-flow#231", title: "Build node", parent: "plans#95", closure: Dev::Plan::Closure::Completed)
    executor = FakePlanExecutor.new
    orchestrator, events = build(store, executor)

    When
    handled = orchestrator.handle(Event::NodeClosed.new(node_ref: ref("ai-flow#231")))

    Then "the sub-plan above the node, the node and its dependent are said — 105 and 252 are not, nothing there moved — and 253 stays blocked on 252"
    handled.plans == refs("plans#106")
    handled.states == { ref("plans#95") => State::Ready, ref("ai-flow#231") => State::Done, ref("ai-flow#253") => State::Blocked }
    sequence_of(events) == [
      ["state", "d3mlabs/plans#95", "ready"],
      ["state", "d3mlabs/ai-flow#231", "done"],
      ["state", "d3mlabs/ai-flow#253", "blocked"],
    ]
    handled.dispatched == []
    executor.dispatches.empty?
  end

  test "handling the same event twice against the same store and executor dispatches once: the second pass derives the node running" do
    Given
    store = base_done_store
    executor = FakePlanExecutor.new
    orchestrator, _events = build(store, executor)
    event = Event::NodeClosed.new(node_ref: ref("dev#10"))

    When
    first = orchestrator.handle(event)
    second = orchestrator.handle(event)

    Then
    first.states == { ref("dev#10") => State::Done, ref("dev#11") => State::Ready }
    first.dispatched.map(&:node) == refs("dev#11")
    second.states == { ref("dev#10") => State::Done, ref("dev#11") => State::Running }
    second.dispatched == []
    dispatched_refs(executor) == refs("dev#11")
  end

  test "a held plan receives an event and dispatches nothing: its ready node derives held and is said so" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, events = build(base_done_store(root_labels: ["held"]), executor)

    When
    handled = orchestrator.handle(Event::NodeClosed.new(node_ref: ref("dev#10")))

    Then
    handled.states == { ref("dev#10") => State::Done, ref("dev#11") => State::Held }
    states(events, "dev#11").fetch("state") == "held"
    executor.dispatches.empty?
  end

  test "a node assigned to another identity is derived and reported, never dispatched (plans#139)" do
    Given
    executor = FakePlanExecutor.new
    orchestrator, events = build(base_done_store(root_assignees: ["alice"]), executor)

    When
    handled = orchestrator.handle(Event::NodeClosed.new(node_ref: ref("dev#10")))

    Then
    handled.states == { ref("dev#10") => State::Done, ref("dev#11") => State::Ready }
    states(events, "dev#11").values_at("state", "driver") == ["ready", "alice"]
    executor.dispatches.empty?
  end

  test "a run that finished after its dispatching driver exited is found done by the next tick, and its dependents dispatch" do
    Given "a driver that dispatched the base and ended; the run finished and its PR is on GitHub; a fresh driver over the same executor"
    store = linear_store
    executor = FakePlanExecutor.new
    first, _first_events = build(store, executor)
    first.reconcile(ref("plans#1"))
    dispatch = executor.dispatches.fetch(0)
    executor.finish(ref("dev#10")) { store.add("dev#10", title: "Base", parent: "plans#1", pull_request: pr("ai/10-base")) }
    executor.wait(timeout: 0)
    second, events = build(store, executor)

    When
    handled = second.handle(Event::RunFinished.new(node_ref: ref("dev#10"), dispatch_id: dispatch.id, conclusion: Run::Outcome::Success))

    Then "nothing of the event is believed: the base reads built off the store and the listing, and the dependent is started on its PR"
    handled.states == { ref("dev#10") => State::Built, ref("dev#11") => State::Ready }
    handled.dispatched.map { |started| [started.node, started.bases] } == [[ref("dev#11"), ["ai/10-base"]]]
    dispatched_refs(executor) == refs("dev#10", "dev#11")
    sequence_of(events).last == ["state", "d3mlabs/dev#11", "running"]
  end

  test "an event at a node another plan's node waits on passes over both plans, each under its own tick lock, and dispatches the dependent there" do
    Given
    store = two_repo_store.add("ai-flow#231", title: "Build node", parent: "plans#95", closure: Dev::Plan::Closure::Completed)
    executor = FakePlanExecutor.new
    locked = []
    orchestrator, _events = build(store, executor, tick_lock: lambda { |plan, pass|
      locked << [plan, :in]
      pass.call.tap { locked << [plan, :out] }
    })

    When
    handled = orchestrator.handle(Event::NodeClosed.new(node_ref: ref("ai-flow#231")))

    Then "the dev plan's node is said and started; its unrelated sibling is not said — nothing there moved"
    handled.plans == refs("plans#106", "dev#500")
    handled.passes.fetch(ref("dev#500")).states == { ref("dev#501") => State::Ready }
    handled.dispatched.map(&:node) == refs("dev#501")
    locked == [[ref("plans#106"), :in], [ref("plans#106"), :out], [ref("dev#500"), :in], [ref("dev#500"), :out]]
  end

  test "a Reconcile derives every active plan of the identity whole and dispatches each one's ready leaves; a held plan and another's are left alone" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Active", assignees: DRIVEN)
      .add("dev#10", title: "Base", parent: "plans#1")
      .add("dev#11", title: "Dependent", parent: "plans#1", blocked_by: ["dev#10"])
      .add("plans#2", title: "Held", assignees: DRIVEN, labels: ["held"])
      .add("dev#20", title: "Held base", parent: "plans#2")
      .add("plans#3", title: "Alice's", assignees: ["alice"])
      .add("dev#30", title: "Alice's base", parent: "plans#3")
    executor = FakePlanExecutor.new
    orchestrator, _events = build(store, executor)

    When
    handled = orchestrator.handle(Event::Reconcile.new(owner_repo: PLANS))

    Then
    handled.plans == refs("plans#1")
    handled.states == { ref("dev#10") => State::Ready, ref("dev#11") => State::Blocked }
    dispatched_refs(executor) == refs("dev#10")
  end

  test "a pass says the run's findings first and a plan with a check failure is derived and said but starts nothing, through #{verb}" do
    Given "the linear plan whose root carries a staged, unapplied split"
    store = linear_store.add(
      "plans#1", title: "Plan", assignees: DRIVEN,
      body: "# Plan\n\n## Subtasks\n<!-- dev-plan:subtasks staged -->\n- a: A — repo d3mlabs/dev\n",
    )
    executor = FakePlanExecutor.new
    orchestrator, events = build(store, executor)

    When
    pass = event ? orchestrator.handle(event).passes.fetch(ref("plans#1")) : orchestrator.reconcile(ref("plans#1"))

    Then
    !pass.buildable?
    pass.checks.count(&:failure?) == 1
    kinds_of(events) == ["state", "state"]
    events.take_while { |event| event.kind == "check" }.size == events.count { |event| event.kind == "check" }
    events.fetch(0).fields.values_at("level", "ref") == ["failure", "d3mlabs/plans#1"]
    pass.states == { ref("dev#10") => State::Ready, ref("dev#11") => State::Blocked }
    executor.dispatches.empty?

    Where
    verb         | event
    "reconcile"  | nil
    "handle"     | Event::HoldLifted.new(node_ref: Dev::Plan::IssueRef.new(owner_repo: PLANS, number: 1))
  end
end
