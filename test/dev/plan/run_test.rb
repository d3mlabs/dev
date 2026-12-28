# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# A node's run as GitHub lists it: one reading of GitHub's status and
# conclusion words, shared by every listing dev reads them from.
transform!(RSpock::AST::Transformation)
class Dev::Plan::RunTest < Minitest::Test
  URL = "https://github.com/d3mlabs/dev/actions/runs/7"

  test "as_listed reads GitHub's #{status.inspect} / #{conclusion.inspect} as #{expected_status} with outcome #{expected_outcome.inspect}" do
    When
    run = Dev::Plan::Run.as_listed(status: status, conclusion: conclusion, url: URL)

    Then "a run elsewhere has no exit status: GitHub lists a conclusion, not how the pass ended"
    run == Dev::Plan::Run.new(status: expected_status, outcome: expected_outcome, url: URL)
    run.in_flight? == in_flight
    !run.exited?

    Where
    status        | conclusion  | expected_status                    | expected_outcome                   | in_flight
    "queued"      | ""          | Dev::Plan::Run::Status::Queued     | nil                                | true
    "waiting"     | ""          | Dev::Plan::Run::Status::Queued     | nil                                | true
    "pending"     | ""          | Dev::Plan::Run::Status::Queued     | nil                                | true
    "requested"   | ""          | Dev::Plan::Run::Status::Queued     | nil                                | true
    "in_progress" | ""          | Dev::Plan::Run::Status::InProgress | nil                                | true
    "completed"   | "success"   | Dev::Plan::Run::Status::Completed  | Dev::Plan::Run::Outcome::Success   | false
    "completed"   | "neutral"   | Dev::Plan::Run::Status::Completed  | Dev::Plan::Run::Outcome::Neutral   | false
    "completed"   | "skipped"   | Dev::Plan::Run::Status::Completed  | Dev::Plan::Run::Outcome::Neutral   | false
    "completed"   | "failure"   | Dev::Plan::Run::Status::Completed  | Dev::Plan::Run::Outcome::Failure   | false
    "completed"   | "cancelled" | Dev::Plan::Run::Status::Completed  | Dev::Plan::Run::Outcome::Failure   | false
    "completed"   | "timed_out" | Dev::Plan::Run::Status::Completed  | Dev::Plan::Run::Outcome::Failure   | false
  end

  # dev#1240: whether the pass ended on its own — exited, with a status —
  # or was killed or died with its driver; what the derivation reads to
  # trust a record's `failure` on a node without the label.
  test "exited? is the exit status's presence: #{label}" do
    Expect
    Dev::Plan::Run.new(status: status, outcome: outcome, url: "local:a", exit_status: exit_status).exited? == exited

    Where
    label                          | status                             | outcome                          | exit_status | exited
    "a pass that failed with 1"    | Dev::Plan::Run::Status::Completed  | Dev::Plan::Run::Outcome::Failure | 1           | true
    "a pass that succeeded"        | Dev::Plan::Run::Status::Completed  | Dev::Plan::Run::Outcome::Success | 0           | true
    "a signaled child"             | Dev::Plan::Run::Status::Completed  | Dev::Plan::Run::Outcome::Failure | nil         | false
    "a pass still running"         | Dev::Plan::Run::Status::InProgress | nil                              | nil         | false
  end
end
