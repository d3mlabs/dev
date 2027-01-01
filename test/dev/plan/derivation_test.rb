# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/fake_plan_store"
require "support/plan_pull_requests"

transform!(RSpock::AST::Transformation)
class Dev::Plan::DerivationTest < Minitest::Test
  State = Dev::Plan::State
  Run = Dev::Plan::Run
  PullRequest = Dev::Plan::PullRequest

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/plans")
  end

  PR_URL = "https://github.com/d3mlabs/dev/pull/9"
  OPEN_PR = PlanPullRequests.pull_request(url: PR_URL, head: "ai/1-x")
  MERGED_PR = PlanPullRequests.pull_request(url: PR_URL, head: "ai/1-x", merged: true)

  def derive(store, root, runs: {})
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref(root))
    Dev::Plan::Derivation.new(reach: reach, runs: runs).call
  end

  def state_of(store, root, node, runs: {})
    derive(store, root, runs:).fetch(ref(node)).state
  end

  test "a leaf #{label} derives #{expected.serialize}" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf", labels: labels, closure: closure, pull_request: pull_request)

    Expect
    state_of(store, "dev#1", "dev#1") == expected

    Where
    label                         | labels     | closure                              | pull_request        | expected
    "open with nothing on it"     | []         | nil                                  | nil                 | State::Ready
    "closed as completed"         | []         | Dev::Plan::Closure::Completed        | nil                 | State::Done
    "with a merged PR"            | []         | nil                                  | MERGED_PR | State::Done
    "closed as not planned"       | []         | Dev::Plan::Closure::NotPlanned       | nil | State::NoChanges
    "with an open PR"             | []         | nil                                  | OPEN_PR | State::Built
    "labelled held"               | ["held"]   | nil                                  | nil                 | State::Held
    "labelled manual"             | ["manual"] | nil                                  | nil                 | State::Manual
    "held and manual"             | ["held", "manual"] | nil                          | nil                 | State::Held
    "held and then closed"        | ["held"] | Dev::Plan::Closure::Completed | nil | State::Done
    "labelled failed"             | ["failed"] | nil                                | nil                 | State::Failed
    "failed and held"             | ["failed", "held"] | nil                        | nil                 | State::Held
    "failed and manual"           | ["failed", "manual"] | nil                      | nil                 | State::Failed
    "failed with an open PR"      | ["failed"] | nil                                | OPEN_PR             | State::Built
    "failed and then closed"      | ["failed"] | Dev::Plan::Closure::Completed      | nil                 | State::Done
  end

  # plans#133: the failure is a mark on the node. The label is read under
  # `held` and above `ready`; a run in flight outranks it, since the pass
  # that clears it is the one running; and the record's `failure` derives
  # `failed` on a node without the label only for a pass that did not
  # exit — killed, or gone with its driver (dev#1240): a pass that exited
  # wrote its label, or never had one to write, and a resumed node is
  # not failed again by the record its pass left.
  test "the `failed` label and the run record: #{label} derives #{expected.serialize}" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf", labels: labels)
    runs = run ? { ref("dev#1") => Run.new(status: run.fetch(0), outcome: run.fetch(1), url: "local:a", exit_status: run[2]) } : {}

    Expect
    state_of(store, "dev#1", "dev#1", runs: runs) == expected

    Where
    label                                                  | labels     | run                                                     | expected
    "the label and no run"                                 | ["failed"] | nil                                                     | State::Failed
    "the label and a run in flight"                        | ["failed"] | [Run::Status::InProgress, nil]                          | State::Running
    "the label and a queued run"                           | ["failed"] | [Run::Status::Queued, nil]                              | State::Queued
    "the label and a neutral run"                          | ["failed"] | [Run::Status::Completed, Run::Outcome::Neutral, 0]      | State::Failed
    "the label and a busy exit"                            | ["failed"] | [Run::Status::Completed, Run::Outcome::Busy, 75]        | State::Failed
    "the label and a failure that exited"                  | ["failed"] | [Run::Status::Completed, Run::Outcome::Failure, 1]      | State::Failed
    "no label and a failure that exited (resumed, or pre-label)" | []   | [Run::Status::Completed, Run::Outcome::Failure, 1]      | State::Ready
    "no label and a failure that did not exit (killed)"    | []         | [Run::Status::Completed, Run::Outcome::Failure, nil]    | State::Failed
    "the label, held, and a failure record"                | ["failed", "held"] | [Run::Status::Completed, Run::Outcome::Failure, 1] | State::Held
  end

  test "a blocker labelled failed blocks its dependent naming the failure" do
    Given
    store = FakePlanStore.new
      .add("dev#1", title: "Base", labels: ["failed"])
      .add("dev#2", title: "Dependent", blocked_by: ["dev#1"])
    derived = derive(store, "dev#2")

    Expect
    derived.fetch(ref("dev#2")).state == State::Blocked
    derived.fetch(ref("dev#2")).reason(from: "d3mlabs/dev") == "blocked by dev#1 (failed)"
  end

  test "runs are the executor's facts: #{label} derives #{expected.serialize}" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf", labels: labels)
    runs = { ref("dev#1") => Run.new(status: status, outcome: outcome, url: "https://github.com/d3mlabs/dev/actions/runs/1") }

    Expect
    state_of(store, "dev#1", "dev#1", runs: runs) == expected

    Where
    label                     | labels   | status                   | outcome                  | expected
    "a run in progress"       | []       | Run::Status::InProgress  | nil                      | State::Running
    "a queued run"            | []       | Run::Status::Queued      | nil                      | State::Queued
    "a failed run"            | []       | Run::Status::Completed   | Run::Outcome::Failure    | State::Failed
    "a busy exit"             | []       | Run::Status::Completed   | Run::Outcome::Busy       | State::Busy
    "a neutral run"           | []       | Run::Status::Completed   | Run::Outcome::Neutral    | State::Ready
    "a run that succeeded"    | []       | Run::Status::Completed   | Run::Outcome::Success    | State::Unmarked
    "a failed run while held" | ["held"] | Run::Status::Completed   | Run::Outcome::Failure    | State::Held
    "a busy exit while held"  | ["held"] | Run::Status::Completed   | Run::Outcome::Busy       | State::Held
    "a success while held"    | ["held"] | Run::Status::Completed   | Run::Outcome::Success    | State::Held
  end

  # dev#1291 (plans#139): a leaf's pass that succeeded left its mark on
  # GitHub — a PR, a completed closure — and the store shows it on the
  # next read; until then the leaf is `unmarked`, the mark its reason,
  # and the driver does not start it again. The label's marks and a run
  # in flight outrank it as they do `failed` and `busy`; the blockers do
  # not — the pass is over whatever they now read.
  test "a leaf whose run succeeded #{label} derives #{expected.serialize}" do
    Given
    store = FakePlanStore.new
      .add("dev#1", title: "Leaf", labels: labels, closure: closure, pull_request: pull_request, blocked_by: blocked_by)
      .add("dev#2", title: "Blocker")
    runs = { ref("dev#1") => Run.new(status: Run::Status::Completed, outcome: Run::Outcome::Success, url: "local:a", exit_status: 0) }
    derived = derive(store, "dev#1", runs: runs).fetch(ref("dev#1"))

    Expect
    derived.state == expected
    derived.reason == (expected == State::Unmarked ? Dev::Plan::Derivation::Derived::UNSEEN_MARK : nil)

    Where
    label                          | labels     | closure                       | pull_request | blocked_by | expected
    "with no mark yet"             | []         | nil                           | nil          | []         | State::Unmarked
    "with its PR read"             | []         | nil                           | OPEN_PR      | []         | State::Built
    "with its PR merged"           | []         | nil                           | MERGED_PR    | []         | State::Done
    "closed as completed"          | []         | Dev::Plan::Closure::Completed | nil          | []         | State::Done
    "labelled failed"              | ["failed"] | nil                           | nil          | []         | State::Failed
    "labelled manual"              | ["manual"] | nil                           | nil          | []         | State::Unmarked
    "blocked since"                | []         | nil                           | nil          | ["dev#2"]  | State::Unmarked
  end

  test "a sub-plan whose driver's run succeeded derives from its nodes, never unmarked: #{label}" do
    Given "the sub-plan's driver ended — at a lull, or at its tally"
    store = FakePlanStore.new
      .add("plans#1", title: "Plan")
      .add("plans#2", title: "Sub-plan", parent: "plans#1")
      .add("dev#10", title: "Node", parent: "plans#2", pull_request: pull_request)
    runs = { ref("plans#2") => Run.new(status: Run::Status::Completed, outcome: Run::Outcome::Success, url: "https://github.com/d3mlabs/plans/actions/runs/4") }

    Expect
    state_of(store, "plans#1", "plans#2", runs: runs) == expected

    Where
    label                   | pull_request | expected
    "a node ready under it" | nil          | State::Ready
    "every node built"      | OPEN_PR      | State::Built
  end

  test "a blocker that is #{label} leaves its dependent #{expected.serialize}" do
    Given
    store = FakePlanStore.new
      .add("dev#1", title: "Base", labels: labels, closure: closure, pull_request: pull_request)
      .add("dev#2", title: "Dependent", blocked_by: ["dev#1"])

    Expect
    state_of(store, "dev#2", "dev#2") == expected

    Where
    label                    | labels     | closure                         | pull_request       | expected
    "done"                   | []         | Dev::Plan::Closure::Completed   | nil                | State::Ready
    "no changes"             | []         | Dev::Plan::Closure::NotPlanned  | nil                | State::Ready
    "built (open PR)"        | []         | nil                             | OPEN_PR | State::Ready
    "ready"                  | []         | nil                             | nil                | State::Blocked
    "manual"                 | ["manual"] | nil                             | nil                | State::Blocked
    "held"                   | ["held"]   | nil                             | nil                | State::Blocked
  end

  test "a blocked node's reason names each blocker with why; a hold on the blocker's plan reads as held by its plan" do
    Given "a node waiting on a sibling and on a node of a held plan"
    store = FakePlanStore.new
      .add("plans#10", title: "Held plan", labels: ["held"])
      .add("dev#5", title: "In the held plan", parent: "plans#10")
      .add("plans#11", title: "Plan")
      .add("dev#6", title: "Sibling", parent: "plans#11")
      .add("dev#7", title: "Waits", parent: "plans#11", blocked_by: ["dev#6", "dev#5"])
    derived = derive(store, "plans#11")

    Expect
    derived.fetch(ref("dev#5")).state == State::Held
    derived.fetch(ref("dev#5")).hold == "held by its plan"
    derived.fetch(ref("dev#7")).state == State::Blocked
    derived.fetch(ref("dev#7")).reason == "blocked by d3mlabs/dev#6 (ready), d3mlabs/dev#5 (held by its plan)"
    derived.fetch(ref("dev#7")).reason(from: "d3mlabs/plans") == "blocked by dev#6 (ready), dev#5 (held by its plan)"
    derived.fetch(ref("dev#6")).reason.nil?
  end

  test "held and busy are distinct: a plan's hold is a label, a busy exit is the executor's" do
    Given
    store = FakePlanStore.new
      .add("plans#10", title: "Plan", labels: ["held"])
      .add("dev#5", title: "Held by plan", parent: "plans#10")
      .add("plans#11", title: "Plan")
      .add("dev#6", title: "Busy", parent: "plans#11")
    runs = { ref("dev#6") => Run.new(status: Run::Status::Completed, outcome: Run::Outcome::Busy, url: "https://github.com/d3mlabs/dev/actions/runs/2") }

    Expect
    state_of(store, "plans#10", "dev#5") == State::Held
    state_of(store, "plans#11", "dev#6", runs: runs) == State::Busy
  end

  test "a sub-plan with nodes #{label} derives #{expected.serialize}" do
    Given
    store = FakePlanStore.new.add("plans#1", title: "Plan").add("plans#2", title: "Sub-plan", parent: "plans#1", labels: sub_plan_labels)
    children.each_with_index do |(closure, pull_request, blocked), index|
      store.add("dev#1#{index}", title: "Node #{index}", parent: "plans#2", closure: closure, pull_request: pull_request,
        blocked_by: blocked ? ["dev#99"] : [])
    end
    store.add("dev#99", title: "Outside, open")

    Expect
    state_of(store, "plans#1", "plans#2") == expected

    Where
    label                               | sub_plan_labels | children | expected
    "all done"                          | []              | [[Dev::Plan::Closure::Completed, nil, false], [Dev::Plan::Closure::NotPlanned, nil, false]] | State::Done
    "all built or done"                 | []              | [[Dev::Plan::Closure::Completed, nil, false], [nil, OPEN_PR, false]] | State::Built
    "one ready"                         | []              | [[Dev::Plan::Closure::Completed, nil, false], [nil, nil, false]]                            | State::Ready
    "every node waiting on the outside" | []              | [[nil, nil, true]]                                                                          | State::Ready
    "held while nodes are open"         | ["held"]        | [[nil, nil, false]]                                                                         | State::Held
    "held once every node is done"      | ["held"]        | [[Dev::Plan::Closure::Completed, nil, false]]                                               | State::Done
    "labelled failed, nodes open"       | ["failed"]      | [[nil, nil, false]]                                                                         | State::Failed
    "failed and held"                   | %w[failed held] | [[nil, nil, false]]                                                                         | State::Held
    "failed once every node is done"    | ["failed"]      | [[Dev::Plan::Closure::Completed, nil, false]]                                               | State::Done
  end

  test "a sub-plan labelled failed derives failed whatever its leaves run: a sub-plan has no run of its own, and one recorded against its ref is nobody's (plans#139)" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan")
      .add("plans#2", title: "Sub-plan", parent: "plans#1", labels: ["failed"])
      .add("dev#10", title: "Node", parent: "plans#2")
    leaf_running = { ref("dev#10") => Run.new(status: Run::Status::InProgress, outcome: nil, url: "https://github.com/d3mlabs/dev/actions/runs/2") }
    stale_own = { ref("plans#2") => Run.new(status: Run::Status::InProgress, outcome: nil, url: "https://github.com/d3mlabs/dev/actions/runs/3") }

    Expect
    state_of(store, "plans#1", "plans#2", runs: leaf_running) == State::Failed
    state_of(store, "plans#1", "plans#2", runs: stale_own) == State::Failed
    state_of(store, "plans#1", "plans#2") == State::Failed
  end

  test "a sub-plan's nodes' runs surface as its progress: #{outcome_label} among them derives #{expected.serialize}" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan")
      .add("plans#2", title: "Sub-plan", parent: "plans#1")
      .add("dev#10", title: "Done", parent: "plans#2", closure: Dev::Plan::Closure::Completed)
      .add("dev#11", title: "Active", parent: "plans#2")
    runs = { ref("dev#11") => Run.new(status: status, outcome: outcome, url: "https://github.com/d3mlabs/dev/actions/runs/2") }

    Expect
    state_of(store, "plans#1", "plans#2", runs: runs) == expected

    Where
    outcome_label | status                  | outcome               | expected
    "a running"   | Run::Status::InProgress | nil                   | State::Running
    "a queued"    | Run::Status::Queued     | nil                   | State::Queued
    "a failed"    | Run::Status::Completed  | Run::Outcome::Failure | State::Failed
    "a busy"      | Run::Status::Completed  | Run::Outcome::Busy    | State::Busy
  end

  test "a sub-plan blocked by a sibling sub-plan derives blocked with the sibling's state as why" do
    Given
    store = FakePlanStore.new
      .add("plans#106", title: "Plan")
      .add("plans#104", title: "Model", parent: "plans#106")
      .add("dev#1", title: "Node", parent: "plans#104")
      .add("plans#105", title: "Executor", parent: "plans#106", blocked_by: ["plans#104"])
      .add("ai-flow#252", title: "Port", parent: "plans#105")
    derived = derive(store, "plans#106")

    Expect
    derived.fetch(ref("plans#104")).state == State::Ready
    derived.fetch(ref("plans#105")).state == State::Blocked
    derived.fetch(ref("plans#105")).reason(from: "d3mlabs/plans") == "blocked by plans#104 (ready)"
  end

  test "an unreadable blocker blocks with 'cannot be read'; a cycle blocks each member naming the cycle" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan")
      .add("dev#1", title: "A", parent: "plans#1", blocked_by: ["dev#2"])
      .add("dev#2", title: "B", parent: "plans#1", blocked_by: ["dev#1"])
      .add("dev#3", title: "C", parent: "plans#1", blocked_by: ["other/private#1"])
    derived = derive(store, "plans#1")

    Expect
    derived.fetch(ref("dev#3")).reason == "blocked by other/private#1 (cannot be read)"
    [derived.fetch(ref("dev#1")).state, derived.fetch(ref("dev#2")).state] == [State::Blocked, State::Blocked]
    [derived.fetch(ref("dev#1")).reason, derived.fetch(ref("dev#2")).reason].any? { |reason| reason.include?("in a blocked_by cycle") }
  end

  test "a node the executor cannot run is a placeholder once nothing else holds it: #{label}" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan")
      .add("dev#1", title: "Base", labels: labels, parent: "plans#1", blocked_by: blocked_by, pull_request: pull_request)
      .add("dev#2", title: "Blocker", parent: "plans#1")
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("plans#1"))
    derived = Dev::Plan::Derivation.new(reach: reach, placeholders: Set[ref("dev#1")]).call

    Expect
    derived.fetch(ref("dev#1")).state == expected

    Where
    label                          | labels     | blocked_by | pull_request | expected
    "open and free"                | []         | []         | nil          | State::Placeholder
    "blocked first"                | []         | ["dev#2"]  | nil          | State::Blocked
    "held first"                   | ["held"]   | []         | nil          | State::Held
    "manual first"                 | ["manual"] | []         | nil          | State::Manual
    "built already (a PR is a PR)" | []         | []         | OPEN_PR      | State::Built
  end

  test "finished? holds for done and no_changes alone" do
    Expect
    State.values.select(&:finished?) == [State::Done, State::NoChanges]
  end

  # dev#1180: a built blocker is a base only through a PR that can merge
  # — mergeable and green. Conflicting or red is no base; a mergeability
  # GitHub has yet to compute is a wait, not a base either way. The
  # blocker stays `built` throughout: the PR is the dependent's reason.
  test "a built blocker whose PR is #{label} #{satisfies ? "is a base" : "blocks its dependent, the PR named"}" do
    Given
    pull_request = PlanPullRequests.pull_request(url: PR_URL, head: "ai/1-x", mergeable: mergeable, checks: checks)
    store = FakePlanStore.new
      .add("dev#1", title: "Base", pull_request: pull_request)
      .add("dev#2", title: "Dependent", blocked_by: ["dev#1"])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#2"))
    derivation = Dev::Plan::Derivation.new(reach: reach)

    When
    derived = derivation.call

    Then
    derived.fetch(ref("dev#1")).state == State::Built
    derivation.satisfies_dependents?(ref("dev#1")) == satisfies
    dependent = derived.fetch(ref("dev#2"))
    [dependent.state, dependent.reason(from: "d3mlabs/dev")] == [satisfies ? State::Ready : State::Blocked, reason]

    Where
    label                    | mergeable                              | checks                       | satisfies | reason
    "mergeable and green"    | PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Success | true      | nil
    "mergeable, no checks"   | PullRequest::Mergeability::Mergeable   | PullRequest::Checks::None    | true      | nil
    "conflicting"            | PullRequest::Mergeability::Conflicting | PullRequest::Checks::Success | false     | "blocked by dev#1 (built, PR conflicting — #{PR_URL})"
    "red"                    | PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Failure | false     | "blocked by dev#1 (built, PR checks failed — #{PR_URL})"
    "conflicting and red"    | PullRequest::Mergeability::Conflicting | PullRequest::Checks::Failure | false     | "blocked by dev#1 (built, PR conflicting and checks failed — #{PR_URL})"
    "still being checked"    | PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Pending | false     | "blocked by dev#1 (built, PR checks running — #{PR_URL})"
    "of unknown mergeability" | PullRequest::Mergeability::Unknown    | PullRequest::Checks::Success | false     | "blocked by dev#1 (built, PR mergeability not yet computed — #{PR_URL})"
  end

  # dev#1181: a PR under `workflows-patch` holds a workflow diff an
  # operator has yet to push — no base, however green its head.
  test "a built blocker whose mergeable green PR carries `workflows-patch` blocks its dependent, the patch named" do
    Given
    pull_request = PlanPullRequests.pull_request(url: PR_URL, head: "ai/1-x", labels: [PullRequest::WORKFLOWS_PATCH_LABEL])
    store = FakePlanStore.new
      .add("dev#1", title: "Base", pull_request: pull_request)
      .add("dev#2", title: "Dependent", blocked_by: ["dev#1"])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#2"))
    derivation = Dev::Plan::Derivation.new(reach: reach)

    When
    derived = derivation.call

    Then
    derived.fetch(ref("dev#1")).state == State::Built
    !derivation.satisfies_dependents?(ref("dev#1"))
    derived.fetch(ref("dev#2")).state == State::Blocked
    derived.fetch(ref("dev#2")).reason(from: "d3mlabs/dev") == "blocked by dev#1 (built, PR workflow patch awaits an operator push — #{PR_URL})"
  end

  test "a node whose PR merged with `workflows-patch` still on it is done, with the caveat as its reason" do
    Given
    merged = PlanPullRequests.pull_request(url: PR_URL, head: "ai/1-x", merged: true, labels: [PullRequest::WORKFLOWS_PATCH_LABEL])
    store = FakePlanStore.new
      .add("dev#1", title: "Base", pull_request: merged)
      .add("dev#2", title: "Dependent", blocked_by: ["dev#1"])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#2"))
    derivation = Dev::Plan::Derivation.new(reach: reach)

    When
    derived = derivation.call

    Then "done satisfies the dependent — the merge happened — and the row says what did not"
    derived.fetch(ref("dev#1")).state == State::Done
    derived.fetch(ref("dev#1")).caveat == "merged with its workflow patch unapplied"
    derived.fetch(ref("dev#1")).reason == "merged with its workflow patch unapplied"
    derivation.satisfies_dependents?(ref("dev#1"))
    derived.fetch(ref("dev#2")).state == State::Ready
    derive(FakePlanStore.new.add("dev#1", title: "Base", pull_request: MERGED_PR), "dev#1").fetch(ref("dev#1")).reason.nil?
  end

  test "a built sub-plan is a base through every node's PR: one conflicting PR among them blocks a dependent, the node and its PR named" do
    Given
    red = PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/12", head: "ai/11-x", mergeable: PullRequest::Mergeability::Conflicting)
    store = FakePlanStore.new
      .add("plans#1", title: "Plan")
      .add("plans#2", title: "Sub-plan", parent: "plans#1")
      .add("dev#10", title: "Green", parent: "plans#2", pull_request: OPEN_PR)
      .add("dev#11", title: "Red", parent: "plans#2", pull_request: red)
      .add("plans#3", title: "Dependent", parent: "plans#1", blocked_by: ["plans#2"])
      .add("dev#20", title: "Node", parent: "plans#3")
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("plans#1"))
    derivation = Dev::Plan::Derivation.new(reach: reach)

    When
    derived = derivation.call

    Then "the sub-plan is built — the PR is a row, never a state — and is no base"
    derived.fetch(ref("plans#2")).state == State::Built
    !derivation.satisfies_dependents?(ref("plans#2"))
    derived.fetch(ref("plans#3")).state == State::Blocked
    derived.fetch(ref("plans#3")).reason(from: "d3mlabs/plans") ==
      "blocked by plans#2 (built, d3mlabs/dev#11: built, PR conflicting — https://github.com/d3mlabs/dev/pull/12)"
  end

  # dev#1338 (plans#128's phase 1): under a rework rule, a built node
  # whose PR is 💥 or ❌ derives `rework` while the last commit on its
  # branch is the driver's own pass and the count is under the cap;
  # the cap spent or a commit by anyone else leaves it `built`, the
  # verdict its reason. Without a rule — a dispatched driver, `graph`,
  # a board over an older record — nothing derives `rework`.
  RULE = Dev::Plan::ReworkRule.new(cap: 2, identity: "JPDuchesne")
  OWN_PASS = Dev::Plan::HeadCommit.new(author: "JPDuchesne", pass: true)

  class << self
    # A 💥/❌ PR with the facts the rework derivation reads. Evaluated in
    # a Where cell, on the class.
    def reworkable_pr(checks: PullRequest::Checks::Failure, mergeable: PullRequest::Mergeability::Mergeable, head_commit: OWN_PASS, passes: nil, spent: false)
      PlanPullRequests.pull_request(
        url: PR_URL, head: "ai/1-x", mergeable: mergeable, checks: checks, head_commit: head_commit,
        rework: passes && PlanPullRequests.rework_count(url: PR_URL, passes: passes, spent: spent),
      )
    end
  end

  REWORKABLE_PR = reworkable_pr

  test "under a rework rule, a built leaf whose PR is #{label} derives #{expected.serialize}, the verdict its reason" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf", pull_request: pull_request)
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#1"))

    When
    derived = Dev::Plan::Derivation.new(reach: reach, rework: RULE).call.fetch(ref("dev#1"))

    Then
    derived.state == expected
    derived.reason == reason
    derived.rework&.outcome == outcome

    Where
    label                                           | pull_request                                                                                                                                                | expected      | outcome                               | reason
    "red, the driver's pass at its head, no count"  | reworkable_pr                                                                                                                                               | State::Rework | Dev::Plan::ReworkRule::Outcome::Due   | "rework 1 of 2 — PR ❌ red"
    "conflicting, one pass spent"                   | reworkable_pr(mergeable: PullRequest::Mergeability::Conflicting, passes: 1)                                                                                 | State::Rework | Dev::Plan::ReworkRule::Outcome::Due   | "rework 2 of 2 — PR 💥 conflicting"
    "red, the head commit not read"                 | reworkable_pr(head_commit: nil)                                                                                                                             | State::Rework | Dev::Plan::ReworkRule::Outcome::Due   | "rework 1 of 2 — PR ❌ red"
    "red, the cap spent"                            | reworkable_pr(passes: 2)                                                                                                                                    | State::Built  | Dev::Plan::ReworkRule::Outcome::Spent | "rework cap spent — 2 of 2, PR still ❌ red"
    "red, the cap spent and marked"                 | reworkable_pr(passes: 2, spent: true)                                                                                                                       | State::Built  | Dev::Plan::ReworkRule::Outcome::Spent | "rework cap spent — 2 of 2, PR still ❌ red"
    "red, a hand's commit at its head"              | reworkable_pr(head_commit: Dev::Plan::HeadCommit.new(author: "pathand", pass: false))                                                                     | State::Built  | Dev::Plan::ReworkRule::Outcome::Taken | "taken by `pathand`"
    "red, the requester's own hand at its head"     | reworkable_pr(head_commit: Dev::Plan::HeadCommit.new(author: "JPDuchesne", pass: false))                                                                  | State::Built  | Dev::Plan::ReworkRule::Outcome::Taken | "taken by `JPDuchesne`"
    "red, another driver's pass at its head"        | reworkable_pr(head_commit: Dev::Plan::HeadCommit.new(author: "other", pass: true))                                                                        | State::Built  | Dev::Plan::ReworkRule::Outcome::Taken | "taken by `other`"
    "pending"                                       | reworkable_pr(checks: PullRequest::Checks::Pending)                                                                                                         | State::Built  | nil                                   | nil
    "mergeable and green"                           | reworkable_pr(checks: PullRequest::Checks::Success)                                                                                                         | State::Built  | nil                                   | nil
    "awaiting a workflow patch"                     | PlanPullRequests.pull_request(url: PR_URL, head: "ai/1-x", labels: [PullRequest::WORKFLOWS_PATCH_LABEL], mergeable: PullRequest::Mergeability::Conflicting) | State::Built  | nil                                   | nil
  end

  test "without a rule, or #{label}, a built leaf whose ❌ PR is the driver's stays built with no verdict" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf", labels: labels, pull_request: REWORKABLE_PR)
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#1"))

    When
    derived = Dev::Plan::Derivation.new(reach: reach, rework: rule).call.fetch(ref("dev#1"))

    Then
    derived.state == State::Built
    derived.rework.nil?
    derived.reason.nil?

    Where
    label               | labels     | rule
    "no rule"           | []         | nil
    "labelled failed"   | ["failed"] | RULE
    "labelled held"     | ["held"]   | RULE
  end

  # A run in flight on a 💥/❌ PR is a rework pass whoever dispatched it:
  # the run's state under a rule or none, with the hand's label or after
  # the dispatching driver lifted it (dev#1351).
  test "a rework pass in flight on the leaf is the run's state, as any node's: #{label} derives #{expected.serialize}, #{labelled ? "with" : "without"} the hand's label, #{rule ? "under" : "without"} the rule" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf", labels: labelled ? ["rework"] : [], pull_request: REWORKABLE_PR)
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#1"))
    runs = { ref("dev#1") => Run.new(status: status, outcome: nil, url: "local:a") }

    Expect
    Dev::Plan::Derivation.new(reach: reach, runs: runs, rework: rule).call.fetch(ref("dev#1")).state == expected

    Where
    label         | status                  | labelled | rule | expected
    "in progress" | Run::Status::InProgress | false    | RULE | State::Running
    "queued"      | Run::Status::Queued     | false    | RULE | State::Queued
    "in progress" | Run::Status::InProgress | true     | RULE | State::Running
    "queued"      | Run::Status::Queued     | true     | RULE | State::Queued
    "in progress" | Run::Status::InProgress | false    | nil  | State::Running
    "queued"      | Run::Status::Queued     | true     | nil  | State::Queued
  end

  # plans#128 (dev#1351): the hand's ask is the `rework` label on the
  # node, derived ahead of the rule's clause — whatever the verdict,
  # the node's other marks, or the absence of a rule — and never for a
  # node whose PR is a base or merged.
  test "a built leaf carrying `rework` whose PR is #{label} derives #{expected.serialize} with #{reason.inspect} as its reason, no verdict, #{rule ? "under the rule" : "without a rule"}" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf", labels: ["rework", *marks], pull_request: pull_request)
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#1"))

    When
    derived = Dev::Plan::Derivation.new(reach: reach, rework: rule).call.fetch(ref("dev#1"))

    Then
    derived.state == expected
    derived.reason == reason
    derived.asked == (expected == State::Rework)
    derived.rework.nil?

    Where
    label                                  | pull_request                                                                           | marks      | rule | expected      | reason
    "red, the driver's own"                | reworkable_pr                                                                          | []         | RULE | State::Rework | "rework asked"
    "red, without a rule"                  | reworkable_pr                                                                          | []         | nil  | State::Rework | "rework asked"
    "red, the cap spent"                   | reworkable_pr(passes: 2, spent: true)                                                  | []         | RULE | State::Rework | "rework asked"
    "red, a hand's commit at its head"     | reworkable_pr(head_commit: Dev::Plan::HeadCommit.new(author: "pathand", pass: false))  | []         | RULE | State::Rework | "rework asked"
    "conflicting, the node also failed"    | reworkable_pr(mergeable: PullRequest::Mergeability::Conflicting)                       | ["failed"] | RULE | State::Rework | "rework asked"
    "red, the node also held"              | reworkable_pr                                                                          | ["held"]   | RULE | State::Rework | "rework asked"
    "pending — a base"                     | reworkable_pr(checks: PullRequest::Checks::Pending)                                    | []         | RULE | State::Built  | nil
    "mergeable and green — a base"         | reworkable_pr(checks: PullRequest::Checks::Success)                                    | []         | RULE | State::Built  | nil
  end

  test "a `rework` label on a node with no open PR derives the node's own state — #{label} — the label no rework's" do
    Given
    store = FakePlanStore.new.add("dev#1", title: "Leaf", labels: ["rework"], pull_request: pull_request)
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#1"))

    When
    derived = Dev::Plan::Derivation.new(reach: reach, rework: RULE).call.fetch(ref("dev#1"))

    Then
    derived.state == expected
    !derived.asked

    Where
    label          | pull_request                                                                  | expected
    "merged"       | PlanPullRequests.pull_request(url: PR_URL, head: "ai/1-x", merged: true)      | State::Done
    "no PR"        | nil                                                                           | State::Ready
  end

  test "a sub-plan with a rework node among built ones derives rework — its driver reworks it — and a dependent waits on it naming the state" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan")
      .add("plans#2", title: "Sub-plan", parent: "plans#1")
      .add("dev#10", title: "Green", parent: "plans#2", pull_request: OPEN_PR)
      .add("dev#11", title: "Red", parent: "plans#2", pull_request: REWORKABLE_PR)
      .add("plans#3", title: "Dependent", parent: "plans#1", blocked_by: ["plans#2"])
      .add("dev#20", title: "Node", parent: "plans#3")
      .add("dev#12", title: "Stacked", parent: "plans#2", blocked_by: ["dev#11"])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("plans#1"))
    derivation = Dev::Plan::Derivation.new(reach: reach, rework: RULE)

    When
    derived = derivation.call

    Then
    derived.fetch(ref("dev#11")).state == State::Rework
    derived.fetch(ref("plans#2")).state == State::Rework
    !derivation.satisfies_dependents?(ref("plans#2"))
    derived.fetch(ref("dev#12")).reason(from: "d3mlabs/dev") == "blocked by dev#11 (rework, PR checks failed — #{PR_URL})"
    derived.fetch(ref("plans#3")).reason(from: "d3mlabs/plans") ==
      "blocked by plans#2 (rework, d3mlabs/dev#11: rework, PR checks failed — #{PR_URL})"
  end

  test "satisfies_dependents? holds for a finished node and never for one still open without a PR" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan")
      .add("dev#1", title: "Done", parent: "plans#1", closure: Dev::Plan::Closure::Completed)
      .add("dev#2", title: "Not planned", parent: "plans#1", closure: Dev::Plan::Closure::NotPlanned)
      .add("dev#3", title: "Ready", parent: "plans#1")
      .add("dev#4", title: "Held", parent: "plans#1", labels: ["held"])
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("plans#1"))
    derivation = Dev::Plan::Derivation.new(reach: reach)

    Expect
    %w[dev#1 dev#2 dev#3 dev#4].map { |node| derivation.satisfies_dependents?(ref(node)) } == [true, true, false, false]
  end

  # plans#139, *the driver is the assignee* (dev#1295): under an identity,
  # a leaf that would be ready and is another's to drive — or nobody's —
  # derives `driven-by`, its reason the driver; without an identity the
  # rule is not applied. Every other state outranks it: a held, blocked,
  # manual or built leaf reads as it did, whoever drives it.
  RELAY = Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost")

  def derive_as(store, root, identity:, runs: {})
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref(root))
    Dev::Plan::Derivation.new(reach: reach, runs: runs, identity: identity).call
  end

  test "under an identity, a ready leaf #{label} derives #{expected.serialize}#{reason ? " — `#{reason}`" : ""}" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: plan_assignees)
      .add("dev#1", title: "Leaf", parent: "plans#1", assignees: assignees)
    derived = derive_as(store, "plans#1", identity: RELAY).fetch(ref("dev#1"))

    Expect
    derived.state == expected
    derived.reason == reason
    derived.driver == (reason&.start_with?("driven by") ? Dev::Plan::DriverIdentity.new(login: driver) : nil)

    Where
    label                                    | plan_assignees        | assignees             | expected        | reason                                         | driver
    "the identity's own"                     | []                    | ["d3mlabs-buildhost"] | State::Ready    | nil                                            | nil
    "inheriting the identity from its plan"  | ["d3mlabs-buildhost"] | []                    | State::Ready    | nil                                            | nil
    "another login's own"                    | ["d3mlabs-buildhost"] | ["jpduchesne"]        | State::DrivenBy | "driven by `jpduchesne`"                       | "jpduchesne"
    "inheriting another login from its plan" | ["jpduchesne"]        | []                    | State::DrivenBy | "driven by `jpduchesne`"                       | "jpduchesne"
    "under a plan with no driver"            | []                    | []                    | State::DrivenBy | "no driver — not driven until one is assigned" | nil
  end

  test "without an identity no leaf is driven-by: the rule is the relay's, and graph has none" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: ["jpduchesne"])
      .add("dev#1", title: "Leaf", parent: "plans#1")
      .add("dev#2", title: "Nobody's", parent: "plans#1")

    Expect "the leaves, and the plan derived from them"
    derive(store, "plans#1").values.map(&:state) == [State::Ready] * 3
    derive_as(store, "plans#1", identity: nil).values.map(&:state) == [State::Ready] * 3
  end

  test "a leaf another drives that is #{label} reads #{expected.serialize}: the marks outrank the driver rule" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: ["jpduchesne"])
      .add("dev#1", title: "Leaf", parent: "plans#1", labels: labels, pull_request: pull_request, blocked_by: blocked_by)
      .add("dev#2", title: "Blocker", parent: "plans#1")
    runs = run ? { ref("dev#1") => Run.new(status: run.fetch(0), outcome: run.fetch(1), url: "local:a") } : {}

    Expect
    derive_as(store, "plans#1", identity: RELAY, runs: runs).fetch(ref("dev#1")).state == expected

    Where
    label          | labels     | pull_request | blocked_by | run                                  | expected
    "held"         | ["held"]   | nil          | []         | nil                                  | State::Held
    "manual"       | ["manual"] | nil          | []         | nil                                  | State::Manual
    "built"        | []         | OPEN_PR      | []         | nil                                  | State::Built
    "blocked"      | []         | nil          | ["dev#2"]  | nil                                  | State::Blocked
    "running"      | []         | nil          | []         | [Run::Status::InProgress, nil]       | State::Running
    "failed"       | ["failed"] | nil          | []         | nil                                  | State::Failed
  end

  test "a sub-plan is ready while a leaf under it is this identity's, driven-by carrying the driver when every startable leaf is another's, and reads its other states as before" do
    Given "plans#2 alice's whole; plans#3 the identity's with one leaf bob took; plans#4 unassigned, inheriting the identity through the root; plans#5 alice's, built"
    store = FakePlanStore.new
      .add("plans#1", title: "Plan", assignees: ["d3mlabs-buildhost"])
      .add("plans#2", title: "Alice's sub-plan", parent: "plans#1", assignees: ["alice"])
      .add("dev#20", title: "Alice's leaf", parent: "plans#2")
      .add("dev#21", title: "Alice's other leaf", parent: "plans#2")
      .add("plans#3", title: "Shared sub-plan", parent: "plans#1")
      .add("dev#30", title: "Bob's leaf", parent: "plans#3", assignees: ["bob"])
      .add("dev#31", title: "The identity's leaf", parent: "plans#3")
      .add("plans#4", title: "Unassigned sub-plan", parent: "plans#1")
      .add("dev#40", title: "Inheriting leaf", parent: "plans#4")
      .add("plans#5", title: "Built sub-plan", parent: "plans#1", assignees: ["alice"])
      .add("dev#50", title: "Built leaf", parent: "plans#5", pull_request: OPEN_PR)
    derived = derive_as(store, "plans#1", identity: RELAY)

    Expect
    derived.fetch(ref("plans#2")).state == State::DrivenBy
    derived.fetch(ref("plans#2")).driver == Dev::Plan::DriverIdentity.new(login: "alice")
    derived.fetch(ref("plans#2")).reason == "driven by `alice`"
    derived.fetch(ref("plans#3")).state == State::Ready
    derived.fetch(ref("dev#30")).state == State::DrivenBy
    derived.fetch(ref("plans#4")).state == State::Ready
    derived.fetch(ref("dev#40")).state == State::Ready
    derived.fetch(ref("plans#5")).state == State::Built
  end
end
