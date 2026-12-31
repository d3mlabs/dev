# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# What a driver knows of the job it runs in: the sender of the event that
# ticked it, when its dispatch carried one, and its own run — or neither
# on a laptop.
transform!(RSpock::AST::Transformation)
class Dev::Plan::DriverJobTest < Minitest::Test
  def job_env(**overrides)
    {
      "GITHUB_ACTIONS" => "true", "GITHUB_REPOSITORY" => "d3mlabs/plans", "GITHUB_RUN_ID" => "50431090212",
      "GITHUB_JOB" => "plan", "DEV_PLAN_REQUESTER" => "JPDuchesne",
    }.merge(overrides)
  end

  test "a hosted driver reads the event's sender off its dispatch and its run off GitHub's variables" do
    When
    job = Dev::Plan::DriverJob.from_environment(job_env)

    Then
    job.hosted?
    job.sender == "JPDuchesne"
    job.run_url == "https://github.com/d3mlabs/plans/actions/runs/50431090212"
  end

  test "a laptop driver has neither: no event sent it, and there is no run" do
    When
    job = Dev::Plan::DriverJob.from_environment(job_env("GITHUB_ACTIONS" => nil, "DEV_PLAN_REQUESTER" => nil))

    Then
    !job.hosted?
    job.sender.nil?
    job.run_url.nil?
    job.dispatch_id.nil?
  end

  test "a driver dispatched by another (#{label}) reads its dispatch id off the environment, blank as unset" do
    When
    job = Dev::Plan::DriverJob.from_environment(job_env("DEV_PLAN_DISPATCH_ID" => value))

    Then
    job.dispatch_id == expected

    Where
    label           | value                     | expected
    "a parent's id" | "20261223T100000Z-ab12"   | "20261223T100000Z-ab12"
    "padded"        | " 20261223T100000Z-ab12 " | "20261223T100000Z-ab12"
    "blank"         | ""                        | nil
  end

  test "a hosted job whose relay exports no sender (#{value.inspect}) is still a job: the sender is one fallback of a requester, not a requirement (dev#1298)" do
    When
    job = Dev::Plan::DriverJob.from_environment(job_env("DEV_PLAN_REQUESTER" => value))

    Then
    job.hosted?
    job.sender.nil?

    Where
    value | _
    nil   | nil
    "  "  | nil
  end
end
