# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"

transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::WorkflowRunTest < Minitest::Test
  def run_with(status:, conclusion: nil)
    Dev::Lifecycle::WorkflowRun.new(id: 42, url: "https://github.com/o/r/actions/runs/42", status:, conclusion:)
  end

  test "a run #{what}: completed? #{completed}, succeeded? #{succeeded}" do
    Expect
    run_with(status:, conclusion:).completed? == completed
    run_with(status:, conclusion:).succeeded? == succeeded

    Where
    what                   | status        | conclusion  | completed | succeeded
    "still queued"         | "queued"      | nil         | false     | false
    "in progress"          | "in_progress" | nil         | false     | false
    "completed green"      | "completed"   | "success"   | true      | true
    "completed red"        | "completed"   | "failure"   | true      | false
    "cancelled"            | "completed"   | "cancelled" | true      | false
  end

  test "runs compare by every field" do
    Expect
    run_with(status: "queued") == run_with(status: "queued")
    run_with(status: "queued").eql?(run_with(status: "queued"))
    run_with(status: "queued").hash == run_with(status: "queued").hash
    run_with(status: "queued") != run_with(status: "completed", conclusion: "success")
    run_with(status: "queued") != Dev::Lifecycle::WorkflowRun.new(id: 43, url: "https://github.com/o/r/actions/runs/42", status: "queued", conclusion: nil)
    run_with(status: "queued") != 42
  end

  test "a run carries when the forge created and last updated it, absent by default, and they tell runs apart" do
    Given
    created = Time.utc(2026, 12, 31, 18, 0, 0)
    updated = Time.utc(2026, 12, 31, 18, 4, 0)
    timed = Dev::Lifecycle::WorkflowRun.new(id: 42, url: "https://github.com/o/r/actions/runs/42", status: "completed", conclusion: "success",
      created_at: created, updated_at: updated)

    Expect
    timed.created_at == created && timed.updated_at == updated
    run_with(status: "completed", conclusion: "success").created_at.nil?
    run_with(status: "completed", conclusion: "success").updated_at.nil?
    timed != run_with(status: "completed", conclusion: "success")
  end
end
