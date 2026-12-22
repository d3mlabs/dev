# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/fake_plan_store"

transform!(RSpock::AST::Transformation)
class Dev::Plan::DerivationTest < Minitest::Test
  State = Dev::Plan::State
  Run = Dev::Plan::Run

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/plans")
  end

  PR_URL = "https://github.com/d3mlabs/dev/pull/9"
  OPEN_PR = Dev::Plan::PullRequest.new(url: PR_URL, head: "ai/1-x", merged: false)
  MERGED_PR = Dev::Plan::PullRequest.new(url: PR_URL, head: "ai/1-x", merged: true)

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
    "a failed run while held" | ["held"] | Run::Status::Completed   | Run::Outcome::Failure    | State::Held
    "a busy exit while held"  | ["held"] | Run::Status::Completed   | Run::Outcome::Busy       | State::Held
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

  test "satisfies_dependents? holds for done, no_changes and built; finished? for done and no_changes alone" do
    Expect
    State.values.select(&:satisfies_dependents?) == [State::Done, State::NoChanges, State::Built]
    State.values.select(&:finished?) == [State::Done, State::NoChanges]
  end
end
