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

    Then
    run == Dev::Plan::Run.new(status: expected_status, outcome: expected_outcome, url: URL)
    run.in_flight? == in_flight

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
end
