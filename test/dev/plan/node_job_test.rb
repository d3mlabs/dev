# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "pathname"

transform!(RSpock::AST::Transformation)
class Dev::Plan::NodeJobTest < Minitest::Test
  PLAN = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 104)
  NODE = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: 1075)
  DRIVER = Dev::Plan::DriverIdentity.new(login: "me")
  OPERATOR = Dev::Plan::Requester.new(logins: ["me"])

  def job_env(**overrides)
    {
      "GITHUB_ACTIONS" => "true", "GITHUB_SERVER_URL" => "https://github.com", "GITHUB_REPOSITORY" => "d3mlabs/dev",
      "GITHUB_RUN_ID" => "50431127744", "GITHUB_JOB" => "build-node", "GITHUB_STEP_SUMMARY" => "/tmp/summary.md",
      "DEV_PLAN_BASES" => "ai/1071-a, ai/1072-b", "DEV_PLAN_REQUESTER" => "JPDuchesne, pat", "DEV_PLAN_DISPATCH_DRIVER" => "d3mlabs-buildhost",
      "DEV_PLAN_DISPATCH_ID" => "20261219T091502Z-7f3a", "DEV_PLAN_MODEL" => "acme-mini",
      "DEV_PLAN_DRIVER_RUN" => "https://github.com/d3mlabs/plans/actions/runs/50431090212",
    }.merge(overrides)
  end

  def local_job(**overrides)
    Dev::Plan::NodeJob.local(**{ plan: PLAN, node: NODE, requester: OPERATOR, driver: DRIVER, driver_ref: "1075" }.merge(overrides))
  end

  test "from_environment reads the dispatch inputs under their DEV_PLAN_* names — the driver's identity among them (plans#139), the requester's logins comma-joined (dev#1298) — and the run from GitHub's variables" do
    When
    job = Dev::Plan::NodeJob.from_environment(plan: PLAN, node: NODE, env: job_env)

    Then
    job.bases == ["ai/1071-a", "ai/1072-b"]
    job.requester == Dev::Plan::Requester.new(logins: ["JPDuchesne", "pat"])
    job.driver == Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost")
    job.dispatch_id == "20261219T091502Z-7f3a"
    job.model == "acme-mini"
    job.driver_run == "https://github.com/d3mlabs/plans/actions/runs/50431090212"
    job.run_url == "https://github.com/d3mlabs/dev/actions/runs/50431127744"
    job.summary_path == Pathname("/tmp/summary.md")
    !job.local?
    job.driver_ref.nil?
    job.driver_command == "dev plan build 104 --model acme-mini"
  end

  test "the verb's --model is over the dispatch input; blank optional inputs read as nil and empty" do
    When
    job = Dev::Plan::NodeJob.from_environment(
      plan: PLAN, node: NODE, model: "acme-large-v2",
      env: job_env("DEV_PLAN_BASES" => "", "DEV_PLAN_DRIVER_RUN" => " ", "GITHUB_STEP_SUMMARY" => nil),
    )

    Then
    job.model == "acme-large-v2"
    job.bases == []
    job.driver_run.nil?
    job.summary_path.nil?
  end

  test "outside a job the run is nil, and a missing #{key} is the typed refusal naming the stub's refresh" do
    Given
    env = job_env("GITHUB_ACTIONS" => nil, key => nil)

    When
    error = assert_raises(Dev::Plan::NodeJob::IncompleteDispatchError) { Dev::Plan::NodeJob.from_environment(plan: PLAN, node: NODE, env: env) }

    Then
    error.message.include?("#{key} is not set")
    error.message.include?("`dev plan init` refreshes a stub from before the input")

    Where
    key                          | _
    "DEV_PLAN_REQUESTER"         | nil
    "DEV_PLAN_DISPATCH_DRIVER"   | nil
    "DEV_PLAN_DISPATCH_ID"       | nil
  end

  test "a dispatch whose driver is a bot's login is refused as not assignable: the stub forwarded a token's login that cannot drive" do
    When
    Dev::Plan::NodeJob.from_environment(plan: PLAN, node: NODE, env: job_env("DEV_PLAN_DISPATCH_DRIVER" => "github-actions[bot]"))

    Then
    raises Dev::Plan::DriverIdentity::NotAssignableError
  end

  test "a dispatched job outside GitHub Actions (a stub run by hand) has no run URL" do
    Expect
    Dev::Plan::NodeJob.from_environment(plan: PLAN, node: NODE, env: job_env("GITHUB_ACTIONS" => nil)).run_url.nil?
  end

  test "a job with a run pushes as the App, which cannot push `.github/workflows/**`; a local one pushes as the operator (dev#1181)" do
    Expect
    Dev::Plan::NodeJob.from_environment(plan: PLAN, node: NODE, env: job_env).app_identity?
    !Dev::Plan::NodeJob.from_environment(plan: PLAN, node: NODE, env: job_env("GITHUB_ACTIONS" => nil)).app_identity?
    !local_job.app_identity?
  end

  test "local mints a job for the operator: they are the requester and drive as this machine's identity, the id is fresh, the bases are left to derive, no run, and the driver's command names the ref they typed with --local" do
    When
    job = local_job(driver_ref: "dev#1075", model: nil, dispatch_id: "20261219T091502Z-0001")

    Then
    job.local?
    job.requester == OPERATOR
    job.driver == DRIVER
    job.dispatch_id == "20261219T091502Z-0001"
    job.bases.nil?
    job.run_url.nil?
    job.driver_run.nil?
    job.summary_path.nil?
    job.driver_ref == "dev#1075"
    job.driver_command == "dev plan build dev#1075 --local"
    local_job.dispatch_id.match?(/\A\d{8}T\d{6}Z-\h{4}\z/)
  end

  test "a local job's driver_command renders the ref as typed (#{driver_ref}) with --local, the model after" do
    Expect
    local_job(driver_ref: driver_ref, model: model).driver_command == command

    Where
    driver_ref  | model       | command
    "plans#104" | nil         | "dev plan build plans#104 --local"
    "dev#1078"  | nil         | "dev plan build dev#1078 --local"
    "1078"      | "acme-mini" | "dev plan build 1078 --local --model acme-mini"
  end
end
