# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/actions_job_context"

transform!(RSpock::AST::Transformation)
class Dev::ActionsJobContextTest < Minitest::Test
  test "inside? reads GitHub's own marker, and only its exact word: #{env.inspect}" do
    Expect
    Dev::ActionsJobContext.inside?(env) == inside

    Where
    env                            | inside
    { "GITHUB_ACTIONS" => "true" } | true
    { "GITHUB_ACTIONS" => "1" }    | false
    { "GITHUB_ACTIONS" => "" }     | false
    { "CI" => "true" }             | false
    {}                             | false
  end

  test "job reads the running job's identity from GitHub's variables" do
    Given "a job's environment"
    env = {
      "GITHUB_ACTIONS" => "true", "GITHUB_RUN_ID" => "48817837576", "GITHUB_RUN_ATTEMPT" => "2",
      "GITHUB_JOB" => "build-game", "GITHUB_REPOSITORY" => "d3mlabs/cellbound-3d",
    }

    When "we read the job"
    job = Dev::ActionsJobContext.job(env)

    Then "the identity is the run, its attempt and the job, named by its repository"
    job.run_id == "48817837576"
    job.attempt == "2"
    job.name == "build-game"
    job.repository == "d3mlabs/cellbound-3d"
    job.to_s == "d3mlabs/cellbound-3d run 48817837576 (build-game)"
  end

  test "a job's lease holder is one filename-safe word that identifies the job and its attempt" do
    Given "a job whose name carries characters a filename should not"
    job = Dev::ActionsJob.new(run_id: "123", attempt: "1", name: "build / game (win64)", repository: "acme/widget")

    Expect "the holder is derived from the identity, with the unsafe runs collapsed, and reads back to the job"
    job.lease_holder == "acme-widget-123-1-build-game-win64"
    job.lease_holder.match?(/\A[A-Za-z0-9._-]+\z/)
  end

  test "job is nil when #{reason}" do
    Expect
    Dev::ActionsJobContext.job(env).nil?

    Where
    reason                        | env
    "not inside a job"            | { "GITHUB_RUN_ID" => "1", "GITHUB_JOB" => "x", "GITHUB_REPOSITORY" => "a/b" }
    "the run id is missing"       | { "GITHUB_ACTIONS" => "true", "GITHUB_JOB" => "x", "GITHUB_REPOSITORY" => "a/b" }
    "the job name is missing"     | { "GITHUB_ACTIONS" => "true", "GITHUB_RUN_ID" => "1", "GITHUB_REPOSITORY" => "a/b" }
    "the repository is missing"   | { "GITHUB_ACTIONS" => "true", "GITHUB_RUN_ID" => "1", "GITHUB_JOB" => "x" }
  end

  test "run_url is the run's page on the job's server — GitHub's own unless the job names another (dev#1106)" do
    Given
    job_env = { "GITHUB_ACTIONS" => "true", "GITHUB_RUN_ID" => "7", "GITHUB_JOB" => "x", "GITHUB_REPOSITORY" => "a/b" }

    Expect
    Dev::ActionsJobContext.run_url(job_env) == "https://github.com/a/b/actions/runs/7"
    Dev::ActionsJobContext.run_url(job_env.merge("GITHUB_SERVER_URL" => "https://ghe.example")) == "https://ghe.example/a/b/actions/runs/7"
    Dev::ActionsJobContext.run_url(job_env.except("GITHUB_ACTIONS")).nil?
  end

  test "a missing attempt reads as the first" do
    Expect
    Dev::ActionsJobContext.job({ "GITHUB_ACTIONS" => "true", "GITHUB_RUN_ID" => "1", "GITHUB_JOB" => "x",
                                 "GITHUB_REPOSITORY" => "a/b" }).attempt == "1"
  end
end
