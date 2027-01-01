# typed: false
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan"
require "support/fake_label_store"
require "support/fake_plan_store"
require "support/plan_pull_requests"

# The one service behind `dev plan hold`/`resume` and the board's keys
# (dev#1278; plans#135): each act a write, a readback and the verdict
# the readback gives, over the fake label store and a build record in a
# temp dir. The readback is judged from what the store answers after
# the write — a store whose writes change nothing is refused, whatever
# the write asked. Handed a board's model and record (dev#1281), a
# written act applies the readback to the model and touches the
# record's wake; a refused one leaves both as they were.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BoardActsTest < Minitest::Test
  Acts = Dev::Plan::BoardActs
  State = Dev::Plan::State
  HELD = Dev::Plan::ResumableMark::HELD
  FAILED = Dev::Plan::ResumableMark::FAILED
  REPO = "d3mlabs/demo"
  PLANS = "d3mlabs/plans"
  # The org's build user, whom `a` hands a row to (dev#1299).
  BUILD_USER = Dev::Plan::DriverIdentity::BUILD_USER_LOGIN

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO, default_org: "d3mlabs")
  end

  # A driver's record under a temp dir: the flag's file is the record's.
  # A dispatched driver's unless `local`.
  def record_in(dir, local: false)
    driver = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("plans#1"), pid: Process.pid, command: "dev plan open #{PLANS}#1#{" --local" if local}", started_at: Time.now,
      checkout: Pathname(dir), local: local,
    )
    Dev::Plan::BuildRecords.new(root: Pathname(dir) / "builds").create(id: "20261230T100000Z-0001", driver: driver)
  end

  # A run record of demo#10's pass in the record, completed with the
  # outcome, or in flight without one.
  def run_in(record, outcome: nil)
    record.write_run(
      Dev::Plan::BuildRecord::RunRecord.new(
        ref: ref("demo#10"), dispatch_id: "20261230T100100Z-0010", status: outcome ? Dev::Plan::Run::Status::Completed : Dev::Plan::Run::Status::InProgress,
        outcome: outcome, exit_status: outcome && 0, pid: 4242, dispatched_at: Time.utc(2026, 12, 30, 10, 1),
        ended_at: outcome && Time.utc(2026, 12, 30, 10, 2),
      ),
    )
  end

  # The plan's store with demo#10 built on the PR given (none unless told).
  def store_with(pull_request: nil)
    FakePlanStore.new
      .add("plans#1", title: "The plan")
      .add("demo#10", title: "Base", parent: "plans#1", pull_request: pull_request)
      .add("demo#11", title: "Dependent", parent: "plans#1", blocked_by: ["demo#10"])
  end

  # demo#10's PR in the standing given.
  def pr(mergeable: Dev::Plan::PullRequest::Mergeability::Mergeable, checks: Dev::Plan::PullRequest::Checks::Success, merged: false, labels: [])
    PlanPullRequests.pull_request(
      url: "https://github.com/#{REPO}/pull/110", head: "ai/10-base", mergeable: mergeable, checks: checks, merged: merged, labels: labels,
    )
  end

  # demo#10's PR by the name of what it waits on, for a Where row: none,
  # merged, or one per standing.
  def pr_of(kind)
    case kind
    when :none then nil
    when :merged then pr(merged: true)
    when :mergeable then pr
    when :pending then pr(checks: Dev::Plan::PullRequest::Checks::Pending)
    when :patch then pr(mergeable: Dev::Plan::PullRequest::Mergeability::Conflicting, labels: [Dev::Plan::PullRequest::WORKFLOWS_PATCH_LABEL])
    when :conflicting then pr(mergeable: Dev::Plan::PullRequest::Mergeability::Conflicting)
    when :red then pr(checks: Dev::Plan::PullRequest::Checks::Failure)
    else raise ArgumentError, kind.inspect
    end
  end

  # A board's model over plans#1: demo#10 in the labels given, demo#11
  # waiting on it — derived as the board derives it, over no runs.
  def model_of(labels: [], paused: false)
    Dev::Plan::BoardModel.derive(reach: reach_of(labels: labels), runs: {}, upstream: false, paused: paused)
  end

  # plans#1's reach: the plan in the plan labels and assignees given,
  # demo#10 its base in the labels and own assignees given, demo#11
  # waiting on it.
  def reach_of(labels: [], plan_labels: [], assignees: [], node_assignees: [])
    store = FakePlanStore.new
      .add("plans#1", title: "The plan", labels: plan_labels, assignees: assignees)
      .add("demo#10", title: "Base", parent: "plans#1", labels: labels, assignees: node_assignees)
      .add("demo#11", title: "Dependent", parent: "plans#1", blocked_by: ["demo#10"])
    Dev::Plan::GraphReader.new(store: store).reach(ref("plans#1"))
  end

  # The identity a drive claims for.
  def identity(login = "jp")
    Dev::Plan::DriverIdentity.new(login: login)
  end

  # @return [Array] each row's state and reason
  # The node rows as the model derives them — the plan's root is a row too
  # (dev#1282) and is left out: what an act changes is the node written and
  # the nodes that wait on it.
  def derived(model)
    model.rows.reject(&:top?).map { |row| [row.ref.relative_to(REPO), row.state, row.reason] }
  end

  test "Acted and Refused are values: equal by act, ref and what the readback said" do
    Expect
    assert_value_semantics(
      Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: true),
      equal_to: Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: true),
      unequal_to: [
        Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: false),
        Acts::Acted.new(act: Acts::Act::Resume, ref: ref("demo#10"), written: true, lifted: [HELD]),
        Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#11"), written: true),
        Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: true, claimed: identity),
        Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: true, released: identity),
      ],
    )
    assert_value_semantics(
      Acts::Refused.new(act: Acts::Act::Hold, ref: ref("demo#10"), reason: "does not carry `held` after the write"),
      equal_to: Acts::Refused.new(act: Acts::Act::Hold, ref: ref("demo#10"), reason: "does not carry `held` after the write"),
      unequal_to: [
        Acts::Refused.new(act: Acts::Act::Hold, ref: ref("demo#10"), reason: "could not be held — HTTP 403"),
        Acts::Refused.new(act: Acts::Act::Resume, ref: ref("demo#10"), reason: "does not carry `held` after the write"),
        Acts::Refused.new(act: Acts::Act::Hold, ref: ref("demo#10"), reason: "does not carry `held` after the write", driver: identity),
      ],
    )
  end

  test "hold puts `held` on an issue and reads it back; one already held has nothing written and says so" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), "ai")
    acts = Acts.new(issues: issues, store: FakePlanStore.new)

    When
    first = acts.hold(ref("demo#10"))
    again = acts.hold(ref("demo#10"))

    Then "one write; the readback is the store's labels after it"
    issues.writes == [[:add, "#{REPO}#10", ["held"]]]
    issues.labels(ref("demo#10")) == ["ai", "held"]
    first == Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: true)
    again == Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: false)
    first.line == "held #{REPO}#10"
    first.line(from: REPO) == "held demo#10"
    again.line(from: REPO) == "demo#10 is already held"
  end

  test "resume lifts #{label}, `held` first, and names what it lifted; an issue carrying neither has nothing written" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried)
    acts = Acts.new(issues: issues, store: store_with)

    When
    result = acts.resume(ref("demo#10"))

    Then
    result == Acts::Acted.new(act: Acts::Act::Resume, ref: ref("demo#10"), written: !removed.empty?, lifted: marks)
    issues.writes == removed.map { |name| [:remove, "#{REPO}#10", name] }
    issues.labels(ref("demo#10")) == left
    result.line(from: REPO) == line

    Where
    label      | carried            | removed            | marks          | left   | line
    "`held`"   | ["held", "ai"]     | ["held"]           | [HELD]         | ["ai"] | "resumed demo#10 — lifted held"
    "`failed`" | ["failed"]         | ["failed"]         | [FAILED]       | []     | "resumed demo#10 — cleared failed"
    "both"     | ["failed", "held"] | ["held", "failed"] | [HELD, FAILED] | []     | "resumed demo#10 — lifted held and cleared failed"
    "neither"  | ["ai"]             | []                 | []             | ["ai"] | "demo#10 is neither held nor failed, and carries no rework count"
  end

  # dev#1338: the resume is the one exit from a cap spent — the count
  # comment on the node's open PR edited back to none, read back.
  test "resume resets the rework count on the node's open PR — #{label} — and says so; the labels' lifting stands beside it" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried)
    pull_request = pr_of(standing)
    counted = issues.seed_comment(pull_request.ref, "#{Dev::Plan::ReworkCount.marker(passes: 2, spent: spent)}\n🔁 rework 2 of 2")
    acts = Acts.new(issues: issues, store: store_with(pull_request: pull_request))

    When
    result = acts.resume(ref("demo#10"))

    Then "the comment reads no passes; the line names the reset"
    result == Acts::Acted.new(act: Acts::Act::Resume, ref: ref("demo#10"), written: true, lifted: marks, count_reset: true)
    result.line(from: REPO) == line
    Dev::Plan::ReworkCount.find(issues.comments(pull_request.ref)) ==
      Dev::Plan::ReworkCount.new(passes: 0, spent: false, comment_id: counted.id, comment_url: counted.url)
    issues.comments(pull_request.ref).fetch(0).body.include?("rework count reset by `dev plan resume #{REPO}#10`")

    Where
    label                                    | carried  | standing   | spent | marks  | line
    "a count spent on a ❌ red PR, no mark"   | []       | :red       | true  | []     | "resumed demo#10 — reset the rework count"
    "a count under the cap, held"            | ["held"] | :red       | false | [HELD] | "resumed demo#10 — lifted held and reset the rework count"
    "a count on a PR mergeable now, no mark" | []       | :mergeable | false | []     | "resumed demo#10 — reset the rework count"
  end

  test "resume has no count to reset when #{label}: the comments are left as they are" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), "held")
    pull_request = pr_of(standing)
    issues.seed_comment(pull_request.ref, comment) if pull_request && comment
    acts = Acts.new(issues: issues, store: store_with(pull_request: pull_request))

    When
    result = acts.resume(ref("demo#10"))

    Then
    result == Acts::Acted.new(act: Acts::Act::Resume, ref: ref("demo#10"), written: true, lifted: [HELD])
    result.line(from: REPO) == "resumed demo#10 — lifted held"
    issues.writes == [[:remove, "#{REPO}#10", "held"]]

    Where
    label                               | standing | comment
    "the node has no PR"                | :none    | nil
    "the PR merged"                     | :merged  | "#{Dev::Plan::ReworkCount.marker(passes: 1)}\n🔁 rework 1 of 3"
    "the PR carries no count"           | :red     | "a review"
    "the count already reads no passes" | :red     | "#{Dev::Plan::ReworkCount.marker(passes: 0)}\n🔁 reset"
  end

  test "a resume whose node the store cannot read is refused before any write" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), "held")
    store = store_with.refuse_next(Dev::Plan::Store::UnreadableError.new("demo#10 cannot be read: HTTP 403"))
    acts = Acts.new(issues: issues, store: store)

    When
    result = acts.resume(ref("demo#10"))

    Then
    result == Acts::Refused.new(act: Acts::Act::Resume, ref: ref("demo#10"), reason: "could not be resumed — demo#10 cannot be read: HTTP 403")
    issues.writes == []
  end

  test "a label write whose readback disagrees is refused by what the store answers, never by what was asked: #{label}" do
    Given "a store whose writes change nothing"
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried).stick!
    acts = Acts.new(issues: issues, store: store_with)

    When
    result = acts.public_send(act, ref("demo#10"))

    Then "the write was made, and the verdict reads the labels after it"
    issues.writes.size == 1
    result == Acts::Refused.new(act: kind, ref: ref("demo#10"), reason: reason)
    result.line == "#{REPO}#10 #{reason}"
    result.line(from: REPO) == "demo#10 #{reason}"

    Where
    label          | act     | carried    | kind                | reason
    "the hold"     | :hold   | []         | Acts::Act::Hold     | "does not carry `held` after the write"
    "the `held`"   | :resume | ["held"]   | Acts::Act::Resume   | "still carries `held` after the write"
    "the `failed`" | :resume | ["failed"] | Acts::Act::Resume   | "still carries `failed` after the write"
  end

  test "a resume whose first mark sticks stops there: the marks after it are not written" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), "held", "failed").stick!
    acts = Acts.new(issues: issues, store: store_with)

    When
    result = acts.resume(ref("demo#10"))

    Then
    result.is_a?(Acts::Refused)
    issues.writes == [[:remove, "#{REPO}#10", "held"]]
  end

  test "a write the store refuses is a Refused with the store's words, never a raise: #{label}" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried).refuse!
    acts = Acts.new(issues: issues, store: store_with)

    When
    result = acts.public_send(act, ref("demo#10"))

    Then
    result == Acts::Refused.new(act: kind, ref: ref("demo#10"), reason: "#{not_done} — gh api repos/#{REPO}/issues/10/labels failed (#{method}): HTTP 403")
    result.line(from: REPO) == "demo#10 #{not_done} — gh api repos/#{REPO}/issues/10/labels failed (#{method}): HTTP 403"

    Where
    label        | act     | carried  | kind              | not_done               | method
    "the hold"   | :hold   | []       | Acts::Act::Hold   | "could not be held"    | "POST"
    "the resume" | :resume | ["held"] | Acts::Act::Resume | "could not be resumed" | "DELETE"
  end

  test "pause sets the record's flag and reads it back; drive by the plan's own driver lifts it and reads it back, claiming nothing" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    issues = FakeLabelStore.new
    acts = Acts.new(issues: issues, store: FakePlanStore.new)

    When
    paused = acts.pause(record)
    paused_flag = record.paused?
    driving = acts.drive(ref("plans#1"), identity: identity, reach: reach_of(assignees: ["jp"]), record: record)

    Then
    paused == Acts::Acted.new(act: Acts::Act::Pause, ref: ref("plans#1"), written: true)
    paused_flag
    driving == Acts::Acted.new(act: Acts::Act::Drive, ref: ref("plans#1"), written: true)
    !record.paused?
    issues.writes == []
    paused.line(from: PLANS) == "paused the driver of plans#1"
    driving.line == "driving #{PLANS}#1"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#139, *driving is claiming* (dev#1296): `b` and `build` are this
  # one act — the claim, the marks, the flag — each judged by its readback.
  test "drive on a plan nobody drives claims it for the identity — assigned, read back — lifts its hold, lifts the flag and wakes the driver, in one line" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    record.pause
    issues = FakeLabelStore.new.seed(ref("plans#1"), "held", "ai")
    acts = Acts.new(issues: issues, store: FakePlanStore.new)
    model = Dev::Plan::BoardModel.derive(reach: reach_of(plan_labels: ["held", "ai"]), runs: {}, upstream: false, paused: true)
    before = derived(model)

    When
    result = acts.drive(ref("plans#1"), identity: identity, reach: reach_of(plan_labels: ["held", "ai"]), model: model, record: record)

    Then "the assignee write, then the hold's removal; the readbacks onto the model — the plan's driver, the rows unheld, the flag"
    result == Acts::Acted.new(act: Acts::Act::Drive, ref: ref("plans#1"), written: true, lifted: [HELD], claimed: identity)
    result.line(from: PLANS) == "driving plans#1 — claimed for `jp` and lifted held"
    issues.writes == [[:assign, "#{PLANS}#1", "jp"], [:remove, "#{PLANS}#1", "held"]]
    issues.assignees(ref("plans#1")) == ["jp"]
    issues.labels(ref("plans#1")) == ["ai"]
    before == [["demo#10", State::Held, "held by its plan"], ["demo#11", State::Held, "held by its plan"]]
    derived(model) == [["demo#10", State::Ready, nil], ["demo#11", State::Blocked, "blocked by #{REPO}#10 (ready)"]]
    model.reach.driver_of(ref("plans#1")) == identity
    model.paused == false
    !record.paused?
    record.woken_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "drive on a plan another identity drives is refused naming the login, nothing written, the flag kept" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    record.pause
    issues = FakeLabelStore.new.seed(ref("plans#1"), "held")
    acts = Acts.new(issues: issues, store: FakePlanStore.new)

    When
    result = acts.drive(ref("plans#1"), identity: identity, reach: reach_of(plan_labels: ["held"], assignees: ["alice"]), record: record)

    Then
    result == Acts::Refused.new(act: Acts::Act::Drive, ref: ref("plans#1"), reason: "is driven by `alice`", driver: identity("alice"))
    result.line(from: PLANS) == "plans#1 is driven by `alice`"
    issues.writes == []
    issues.labels(ref("plans#1")) == ["held"]
    record.paused?
    record.woken_at.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the build user among a plan's assignees is its driver: a developer's drive is refused naming it, the build user's drive claims nothing" do
    Given
    assignees = ["alice", Dev::Plan::DriverIdentity::BUILD_USER_LOGIN]
    acts = Acts.new(issues: FakeLabelStore.new, store: FakePlanStore.new)

    When
    developer = acts.drive(ref("plans#1"), identity: identity("alice"), reach: reach_of(assignees: assignees))
    relay = acts.drive(ref("plans#1"), identity: identity(Dev::Plan::DriverIdentity::BUILD_USER_LOGIN), reach: reach_of(assignees: assignees))

    Then
    developer == Acts::Refused.new(
      act: Acts::Act::Drive, ref: ref("plans#1"), reason: "is driven by `#{Dev::Plan::DriverIdentity::BUILD_USER_LOGIN}`",
      driver: identity(Dev::Plan::DriverIdentity::BUILD_USER_LOGIN),
    )
    relay == Acts::Acted.new(act: Acts::Act::Drive, ref: ref("plans#1"), written: false)
    relay.line(from: PLANS) == "plans#1 is already driven, and carries no mark"
  end

  test "a claim whose readback names another driver — a relay that claimed first — is refused as theirs, the readback onto the model" do
    Given "a store that lists the other relay first, as GitHub lists the earlier assignee"
    issues = FakeLabelStore.new
    issues.seed_assignee(ref("plans#1"), "bob")
    acts = Acts.new(issues: issues, store: FakePlanStore.new)
    model = Dev::Plan::BoardModel.derive(reach: reach_of, runs: {}, upstream: false)

    When "the reach read before bob's claim says nobody drives"
    result = acts.drive(ref("plans#1"), identity: identity, reach: reach_of, model: model)

    Then
    result == Acts::Refused.new(act: Acts::Act::Drive, ref: ref("plans#1"), reason: "is driven by `bob` after the write", driver: identity("bob"))
    issues.writes == [[:assign, "#{PLANS}#1", "jp"]]
    model.reach.driver_of(ref("plans#1")).nil?
  end

  test "a claim the store refuses, or whose readback lacks the login, is a Refused with the port's words: #{label}" do
    Given
    issues = FakeLabelStore.new
    posture.call(issues)
    acts = Acts.new(issues: issues, store: FakePlanStore.new)

    When
    result = acts.drive(ref("plans#1"), identity: identity, reach: reach_of)

    Then
    result.is_a?(Acts::Refused)
    result.driver.nil?
    result.line(from: PLANS) == "plans#1 could not be driven from — #{words}"

    Where
    label                    | posture                                  | words
    "the readback lacks it"  | ->(store) { store.stick_assignees! }     | "jp could not be assigned to #{PLANS}#1: not among its assignees after the write"
    "the store refuses"      | ->(store) { store.refuse_assign! }       | "gh api repos/#{PLANS}/issues/1/assignees failed: HTTP 403"
  end

  test "the verb hands no record: a drive claims and lifts the marks on the store alone, and a mark the readback keeps is the refusal" do
    Given
    issues = FakeLabelStore.new.seed(ref("plans#1"), "held", "failed")
    stuck = FakeLabelStore.new.seed(ref("plans#1"), "held").stick!
    acts = Acts.new(issues: issues, store: FakePlanStore.new)

    When
    result = acts.drive(ref("plans#1"), identity: identity, reach: reach_of(plan_labels: ["held", "failed"]))
    refused = Acts.new(issues: stuck, store: FakePlanStore.new).drive(ref("plans#1"), identity: identity, reach: reach_of(plan_labels: ["held"]))

    Then
    result == Acts::Acted.new(act: Acts::Act::Drive, ref: ref("plans#1"), written: true, lifted: [HELD, FAILED], claimed: identity)
    result.line(from: PLANS) == "driving plans#1 — claimed for `jp` and lifted held and cleared failed"
    issues.labels(ref("plans#1")) == []
    refused == Acts::Refused.new(act: Acts::Act::Drive, ref: ref("plans#1"), reason: "still carries `held` after the write")
    stuck.assignees(ref("plans#1")) == ["jp"]
  end

  # plans#139, *the driver is the assignee* (dev#1299): the board's `a` is
  # the hand-off — the build user onto the row's assignees, read back, the
  # model re-derived — and lifts no hold; `r` is the other event.
  test "assign hands a held plan to the build user — assigned beside its owner, read back onto the model as its driver — the hold untouched, the driver woken" do
    Given "alice's plan, held; its driver's record"
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    issues = FakeLabelStore.new.seed(ref("plans#1"), "held")
    issues.seed_assignee(ref("plans#1"), "alice")
    acts = Acts.new(issues: issues, store: FakePlanStore.new)
    reach = reach_of(plan_labels: ["held"], assignees: ["alice"])
    model = Dev::Plan::BoardModel.derive(reach: reach, runs: {}, upstream: false)

    When
    result = acts.assign(ref("plans#1"), reach: reach, model: model, record: record)

    Then "one write, of the assignee; `held` is still on the issue and on the rows; the build user drives the tree"
    result == Acts::Acted.new(act: Acts::Act::Assign, ref: ref("plans#1"), written: true)
    result.line(from: PLANS) == "handed plans#1 to `#{BUILD_USER}`"
    issues.writes == [[:assign, "#{PLANS}#1", BUILD_USER]]
    issues.assignees(ref("plans#1")) == ["alice", BUILD_USER]
    issues.labels(ref("plans#1")) == ["held"]
    derived(model) == [["demo#10", State::Held, "held by its plan"], ["demo#11", State::Held, "held by its plan"]]
    model.reach.driver_of(ref("plans#1")) == identity(BUILD_USER)
    model.reach.driver_of(ref("demo#10")) == identity(BUILD_USER)
    record.woken_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "assign on a node hands that node alone: its own assignees carry the build user, its siblings still inherit the plan's driver" do
    Given
    issues = FakeLabelStore.new
    acts = Acts.new(issues: issues, store: FakePlanStore.new)
    reach = reach_of(assignees: ["jp"])
    model = Dev::Plan::BoardModel.derive(reach: reach, runs: {}, upstream: false)

    When
    result = acts.assign(ref("demo#10"), reach: reach, model: model)

    Then
    result == Acts::Acted.new(act: Acts::Act::Assign, ref: ref("demo#10"), written: true)
    result.line == "handed #{REPO}#10 to `#{BUILD_USER}`"
    issues.writes == [[:assign, "#{REPO}#10", BUILD_USER]]
    model.reach.driver_of(ref("demo#10")) == identity(BUILD_USER)
    model.reach.driver_of(ref("demo#11")) == identity
    model.reach.driver_of(ref("plans#1")) == identity
  end

  test "assign on a row already handed to the build user writes nothing and says so" do
    Given
    issues = FakeLabelStore.new
    acts = Acts.new(issues: issues, store: FakePlanStore.new)

    When
    result = acts.assign(ref("plans#1"), reach: reach_of(assignees: ["jp", BUILD_USER]))

    Then
    result == Acts::Acted.new(act: Acts::Act::Assign, ref: ref("plans#1"), written: false)
    result.line(from: PLANS) == "plans#1 is already handed to `#{BUILD_USER}`"
    issues.writes == []
  end

  test "an assign the store refuses, or whose readback lacks the build user, is a Refused with the port's words: #{label}" do
    Given
    issues = FakeLabelStore.new
    posture.call(issues)
    acts = Acts.new(issues: issues, store: FakePlanStore.new)
    model = Dev::Plan::BoardModel.derive(reach: reach_of, runs: {}, upstream: false)

    When
    result = acts.assign(ref("plans#1"), reach: reach_of, model: model)

    Then
    result.is_a?(Acts::Refused)
    result.act == Acts::Act::Assign
    result.line(from: PLANS) == "plans#1 could not be handed to `#{BUILD_USER}` — #{words}"
    model.reach.driver_of(ref("plans#1")).nil?

    Where
    label                    | posture                                  | words
    "the readback lacks it"  | ->(store) { store.stick_assignees! }     | "#{BUILD_USER} could not be assigned to #{PLANS}#1: not among its assignees after the write"
    "the store refuses"      | ->(store) { store.refuse_assign! }       | "gh api repos/#{PLANS}/issues/1/assignees failed: HTTP 403"
  end

  # The board's `u` is the undoing: the driving identity among the row's
  # own assignees off, so a node inherits and a root becomes nobody's.
  test "release on a node takes #{label} off its assignees, read back onto the model: the node derives its driver from its plan again — or from the owner left beside it" do
    Given "jp's plan; demo#10 handed to #{label}, its own driver"
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    issues = FakeLabelStore.new
    assignees.each { |login| issues.seed_assignee(ref("demo#10"), login) }
    acts = Acts.new(issues: issues, store: FakePlanStore.new)
    reach = reach_of(assignees: ["jp"], node_assignees: assignees)
    model = Dev::Plan::BoardModel.derive(reach: reach, runs: {}, upstream: false)
    before = model.reach.driver_of(ref("demo#10"))

    When
    result = acts.release(ref("demo#10"), reach: reach, model: model, record: record)

    Then
    before == identity(released)
    result == Acts::Acted.new(act: Acts::Act::Release, ref: ref("demo#10"), written: true, released: identity(released))
    result.line == "released #{REPO}#10 from `#{released}`"
    issues.writes == [[:unassign, "#{REPO}#10", released]]
    issues.assignees(ref("demo#10")) == left
    model.reach.driver_of(ref("demo#10")) == identity(after)
    record.woken_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                              | assignees                | released    | left       | after
    "the build user"                   | [BUILD_USER]             | BUILD_USER  | []         | "jp"
    "the build user beside its owner"  | ["alice", BUILD_USER]    | BUILD_USER  | ["alice"]  | "alice"
    "a developer"                      | ["alice"]                | "alice"     | []         | "jp"
  end

  test "release on a root takes its driver off: the root, and every node inheriting from it, derives as nobody's" do
    Given
    issues = FakeLabelStore.new
    issues.seed_assignee(ref("plans#1"), "jp")
    acts = Acts.new(issues: issues, store: FakePlanStore.new)
    reach = reach_of(assignees: ["jp"])
    model = Dev::Plan::BoardModel.derive(reach: reach, runs: {}, upstream: false)

    When
    result = acts.release(ref("plans#1"), reach: reach, model: model)

    Then
    result == Acts::Acted.new(act: Acts::Act::Release, ref: ref("plans#1"), written: true, released: identity)
    result.line(from: PLANS) == "released plans#1 from `jp`"
    issues.assignees(ref("plans#1")) == []
    model.reach.driver_of(ref("plans#1")).nil?
    model.reach.driver_of(ref("demo#10")).nil?
  end

  test "release on a row with no driver of its own — a node inheriting its plan's — writes nothing and says so" do
    Given
    issues = FakeLabelStore.new
    acts = Acts.new(issues: issues, store: FakePlanStore.new)

    When
    result = acts.release(ref("demo#10"), reach: reach_of(assignees: ["jp"]))

    Then
    result == Acts::Acted.new(act: Acts::Act::Release, ref: ref("demo#10"), written: false)
    result.line == "#{REPO}#10 has no driver of its own to release"
    issues.writes == []
  end

  test "a release the store refuses, or whose readback still lists the login, is a Refused with the port's words: #{label}" do
    Given
    issues = FakeLabelStore.new
    issues.seed_assignee(ref("plans#1"), "jp")
    posture.call(issues)
    acts = Acts.new(issues: issues, store: FakePlanStore.new)
    model = Dev::Plan::BoardModel.derive(reach: reach_of(assignees: ["jp"]), runs: {}, upstream: false)

    When
    result = acts.release(ref("plans#1"), reach: reach_of(assignees: ["jp"]), model: model)

    Then
    result.is_a?(Acts::Refused)
    result.act == Acts::Act::Release
    result.line(from: PLANS) == "plans#1 could not be released — #{words}"
    model.reach.driver_of(ref("plans#1")) == identity

    Where
    label                       | posture                                  | words
    "the readback still has it" | ->(store) { store.stick_assignees! }     | "jp could not be unassigned from #{PLANS}#1: still among its assignees after the write"
    "the store refuses"         | ->(store) { store.refuse_assign! }       | "gh api repos/#{PLANS}/issues/1/assignees failed: HTTP 403"
  end

  test "a pause the system refuses — the record's directory gone — is a Refused with the system's words" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    FileUtils.rm_rf(record.paused_path.dirname)
    acts = Acts.new(issues: FakeLabelStore.new, store: FakePlanStore.new)

    When
    result = acts.pause(record)

    Then
    result.is_a?(Acts::Refused)
    result.act == Acts::Act::Pause
    result.ref == ref("plans#1")
    result.line(from: PLANS).start_with?("the driver of plans#1 could not be paused — No such file or directory")
    !record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a drive whose readback still finds the flag — one the removal could not take — is refused by the readback" do
    Given "a flag that is a directory: the removal leaves it, and the record still reads paused"
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    record.paused_path.mkpath
    acts = Acts.new(issues: FakeLabelStore.new, store: FakePlanStore.new)

    When
    result = acts.drive(ref("plans#1"), identity: identity, reach: reach_of(assignees: ["jp"]), record: record)

    Then
    result == Acts::Refused.new(act: Acts::Act::Drive, ref: ref("plans#1"), reason: "is still paused after the write")
    result.line(from: PLANS) == "plans#1 is still paused after the write"
    record.paused?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # An act at a board (dev#1281): the readback onto the model, the wake touched.
  test "a written hold applies the store's labels to the model — the node held, its dependent blocked by it — and touches the record's wake, writing nothing into it" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    model = model_of
    acts = Acts.new(issues: FakeLabelStore.new.seed(ref("demo#10"), "ai"), store: FakePlanStore.new)
    before = derived(model)

    When
    result = acts.hold(ref("demo#10"), model: model, record: record)

    Then "the rows read as the driver's next pass will derive them; the wake exists, empty, its mtime the fact"
    result == Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: true)
    before == [["demo#10", State::Ready, nil], ["demo#11", State::Blocked, "blocked by #{REPO}#10 (ready)"]]
    derived(model) == [["demo#10", State::Held, "held"], ["demo#11", State::Blocked, "blocked by #{REPO}#10 (held)"]]
    record.woken_at.is_a?(Time)
    record.wake_path.size.zero?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a written resume applies the labels the last removal answered: #{label}" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    model = model_of(labels: carried)
    acts = Acts.new(issues: FakeLabelStore.new.seed(ref("demo#10"), *carried), store: store_with)

    When
    result = acts.resume(ref("demo#10"), model: model, record: record)

    Then
    result.is_a?(Acts::Acted)
    result.written
    derived(model) == [["demo#10", State::Ready, nil], ["demo#11", State::Blocked, "blocked by #{REPO}#10 (ready)"]]
    record.woken_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label              | carried
    "held"             | ["held"]
    "failed"           | ["failed"]
    "held and failed"  | ["held", "failed"]
  end

  test "a label act that writes nothing or is refused changes neither the model nor the wake: #{label}" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    model = model_of(labels: carried)
    issues = FakeLabelStore.new.seed(ref("demo#10"), *carried)
    posture.call(issues)
    acts = Acts.new(issues: issues, store: store_with)
    before = derived(model)

    When
    result = acts.public_send(act, ref("demo#10"), model: model, record: record)

    Then
    result.is_a?(verdict)
    derived(model) == before
    record.woken_at.nil?
    !record.wake_path.exist?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                              | act     | carried  | posture                     | verdict
    "a hold already standing"          | :hold   | ["held"] | ->(_store) {}               | Acts::Acted
    "a resume with nothing to lift"    | :resume | []       | ->(_store) {}               | Acts::Acted
    "a hold the store refuses"         | :hold   | []       | ->(store) { store.refuse! } | Acts::Refused
    "a hold whose readback lacks it"   | :hold   | []       | ->(store) { store.stick! }  | Acts::Refused
    "a resume whose readback keeps it" | :resume | ["held"] | ->(store) { store.stick! }  | Acts::Refused
  end

  test "a label act handed a model whose rows are the stream's — no reach to derive over — leaves the rows and still wakes the driver" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    row = Dev::Plan::BoardModel::Row.from_h({ "ref" => "#{REPO}#10", "plan" => "#{PLANS}#1", "title" => "Base", "state" => "ready" })
    model = Dev::Plan::BoardModel.new(rows: [row])
    acts = Acts.new(issues: FakeLabelStore.new, store: FakePlanStore.new)

    When
    result = acts.hold(ref("demo#10"), model: model, record: record)

    Then
    result.written
    model.rows.map(&:state) == [State::Ready]
    record.woken_at.is_a?(Time)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "pause and drive apply the flag read back to the model and touch the wake each time; a drive the readback refuses changes neither" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    model = model_of
    acts = Acts.new(issues: FakeLabelStore.new, store: FakePlanStore.new)

    When
    paused = acts.pause(record, model: model)
    paused_in_model = model.paused
    woken_by_pause = record.woken_at
    driving = acts.drive(ref("plans#1"), identity: identity, reach: reach_of(assignees: ["jp"]), model: model, record: record)
    driving_in_model = model.paused
    woken_by_drive = record.woken_at
    record.paused_path.mkpath
    refused = acts.drive(ref("plans#1"), identity: identity, reach: reach_of(assignees: ["jp"]), model: model, record: record)

    Then
    paused.is_a?(Acts::Acted)
    paused_in_model == true
    woken_by_pause.is_a?(Time)
    driving.is_a?(Acts::Acted)
    driving_in_model == false
    woken_by_drive >= woken_by_pause
    refused == Acts::Refused.new(act: Acts::Act::Drive, ref: ref("plans#1"), reason: "is still paused after the write")
    model.paused == false
    record.woken_at == woken_by_drive
    record.wake_path.size.zero?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a wake the system refuses after the flag was lifted — the record's directory gone under it — is a Refused with the system's words" do
    Given "a record whose directory goes away between the removal and the wake"
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    record.define_singleton_method(:unpause) { FileUtils.rm_rf(dir) }
    acts = Acts.new(issues: FakeLabelStore.new, store: FakePlanStore.new)

    When
    result = acts.drive(ref("plans#1"), identity: identity, reach: reach_of(assignees: ["jp"]), record: record)

    Then
    result.is_a?(Acts::Refused)
    result.act == Acts::Act::Drive
    result.line(from: PLANS).start_with?("plans#1 could not be driven from — No such file or directory")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the verbs hand no model and no record: a hold and a resume act on the store alone" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), "held")
    acts = Acts.new(issues: issues, store: store_with)

    When
    resumed = acts.resume(ref("demo#10"))
    held = acts.hold(ref("demo#10"))

    Then
    resumed == Acts::Acted.new(act: Acts::Act::Resume, ref: ref("demo#10"), written: true, lifted: [HELD])
    held == Acts::Acted.new(act: Acts::Act::Hold, ref: ref("demo#10"), written: true)
    issues.labels(ref("demo#10")) == ["held"]
  end

  # plans#128 (dev#1351): a rework is asked of the node — the `rework`
  # label on it, written and read back as `held` is — for whichever
  # driver next derives the node; the act knows no driver and no record
  # but the wake a board hands it.
  test "rework on a built node whose PR is #{label} puts `rework` on the node, reads it back and says the row follows; asked again, nothing is written and it says so" do
    Given
    issues = FakeLabelStore.new.seed(ref("demo#10"), "ai")
    acts = Acts.new(issues: issues, store: store_with(pull_request: pr_of(standing)))

    When
    first = acts.rework(ref("demo#10"))
    again = acts.rework(ref("demo#10"))

    Then "one write; the readback is the store's labels after it"
    first == Acts::Acted.new(act: Acts::Act::Rework, ref: ref("demo#10"), written: true)
    again == Acts::Acted.new(act: Acts::Act::Rework, ref: ref("demo#10"), written: false)
    first.line(from: REPO) == "rework asked for demo#10 — the row follows at the driver's next pass"
    again.line(from: REPO) == "a rework of demo#10 is already asked"
    issues.writes == [[:add, "#{REPO}#10", ["rework"]]]
    issues.labels(ref("demo#10")) == ["ai", "rework"]

    Where
    standing     | label
    :conflicting | "💥 conflicting"
    :red         | "❌ red"
  end

  test "a written rework applies the store's labels to the model — the node reading rework asked, its dependent blocked by it — and touches the record's wake" do
    Given "a board over demo#10 built on a red PR"
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir)
    store = store_with(pull_request: pr_of(:red))
    model = Dev::Plan::BoardModel.derive(reach: Dev::Plan::GraphReader.new(store: store).reach(ref("plans#1")), runs: {}, upstream: false)
    acts = Acts.new(issues: FakeLabelStore.new, store: store)
    before = derived(model)

    When
    result = acts.rework(ref("demo#10"), model: model, record: record)

    Then "the rows read as the next pass will derive them; the wake exists, empty, its mtime the fact"
    result == Acts::Acted.new(act: Acts::Act::Rework, ref: ref("demo#10"), written: true)
    before == [["demo#10", State::Built, nil], ["demo#11", State::Blocked, "blocked by #{REPO}#10 (built, PR checks failed — https://github.com/#{REPO}/pull/110)"]]
    derived(model) == [["demo#10", State::Rework, "rework asked"], ["demo#11", State::Blocked, "blocked by #{REPO}#10 (rework, PR checks failed — https://github.com/#{REPO}/pull/110)"]]
    record.woken_at.is_a?(Time)
    record.wake_path.size.zero?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "rework is refused, nothing written and the driver not woken, when #{label}" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir, local: true)
    issues = FakeLabelStore.new
    acts = Acts.new(issues: issues, store: store_with(pull_request: pr_of(standing)))

    When
    result = acts.rework(ref("demo#10"), record: record)

    Then
    result == Acts::Refused.new(act: Acts::Act::Rework, ref: ref("demo#10"), reason: reason)
    result.line(from: REPO) == "demo#10 #{reason}"
    issues.writes == []
    record.woken_at.nil?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                             | standing     | reason
    "the node has no PR"              | :none        | "has no open PR to rework"
    "the node's PR merged"            | :merged      | "has no open PR to rework"
    "the PR is mergeable"             | :mergeable   | "has a PR whose standing is mergeable, not conflicting or red — nothing to rework"
    "the PR is pending"               | :pending     | "has a PR whose standing is pending, not conflicting or red — nothing to rework"
    "the PR awaits a workflow patch"  | :patch       | "has a PR whose standing is patch, not conflicting or red — nothing to rework"
  end

  test "rework on a node whose pass is in flight in a record is no refusal: the act knows no driver, the derivation says the run" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir, local: true)
    run_in(record)
    issues = FakeLabelStore.new
    acts = Acts.new(issues: issues, store: store_with(pull_request: pr_of(:red)))

    When
    result = acts.rework(ref("demo#10"), record: record)

    Then
    result == Acts::Acted.new(act: Acts::Act::Rework, ref: ref("demo#10"), written: true)
    issues.labels(ref("demo#10")) == ["rework"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a rework whose readback disagrees — the label not there after the write — is a Refused, the driver not woken" do
    Given "a store whose writes change nothing"
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir, local: true)
    acts = Acts.new(issues: FakeLabelStore.new.stick!, store: store_with(pull_request: pr(mergeable: Dev::Plan::PullRequest::Mergeability::Conflicting)))

    When
    result = acts.rework(ref("demo#10"), record: record)

    Then
    result == Acts::Refused.new(act: Acts::Act::Rework, ref: ref("demo#10"), reason: "does not carry `rework` after the write")
    record.woken_at.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a rework the store refuses is a Refused with its words: #{label}" do
    Given
    dir = Dir.mktmpdir("dev-plan-acts-")
    record = record_in(dir, local: true)
    store = store_with(pull_request: pr(mergeable: Dev::Plan::PullRequest::Mergeability::Conflicting))
    store.refuse_next(Dev::Plan::Store::UnreadableError.new("demo#10 cannot be read: HTTP 403")) if unreadable
    issues = FakeLabelStore.new
    issues.refuse! unless unreadable
    acts = Acts.new(issues: issues, store: store)

    When
    result = acts.rework(ref("demo#10"), record: record)

    Then
    result.is_a?(Acts::Refused)
    result.act == Acts::Act::Rework
    result.line(from: REPO).start_with?("demo#10 could not be asked to rework — #{words}")
    record.woken_at.nil?

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                           | unreadable | words
    "the node cannot be read"       | true       | "demo#10 cannot be read: HTTP 403"
    "the label write is refused"    | false      | "gh api repos/#{REPO}/issues/10/labels failed (POST): HTTP 403"
  end
end
