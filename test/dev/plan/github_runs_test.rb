# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# A stand-in for Dev::Plan::CommandLine: answers captures in order and
# records every call, so a test asserts both the argv and what gh's
# words became.
class RecordingPlanExecutor
  attr_reader :calls

  def initialize(responses)
    @responses = responses
    @calls = []
  end

  def capture(*argv, stdin: nil)
    @calls << { argv: argv, stdin: stdin }
    @responses.shift || ["", "unexpected call: #{argv.inspect}", false]
  end
end unless defined?(RecordingPlanExecutor)

# The plan workflow's runs as GitHub lists them: each node's latest run,
# found by the name the stub gave it — what `dev plan push` reads to
# refuse an edit under a running pass (dev#1079).
transform!(RSpock::AST::Transformation)
class Dev::Plan::GithubRunsTest < Minitest::Test
  PLAN = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 106)
  NODE = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: 1079)
  OTHER = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: 1078)
  LISTING = "repos/d3mlabs/dev/actions/workflows/dev-plan.yml/runs?event=workflow_dispatch&per_page=100"

  def run_json(subject, id:, status:, conclusion: nil, number: 1)
    title = subject == PLAN ? "plan build #{PLAN} #{id}" : "plan build-node #{PLAN} #{subject} #{id}"
    { display_title: title, status: status, conclusion: conclusion, html_url: "https://github.com/d3mlabs/dev/actions/runs/#{number}" }
  end

  def listing(*runs)
    [JSON.generate(workflow_runs: runs), "", true]
  end

  test "latest reads one listing per repo and keeps the first run named for each ref — GitHub lists newest first" do
    Given
    executor = RecordingPlanExecutor.new([
      listing(
        run_json(NODE, id: "b", status: "in_progress", number: 3),
        run_json(OTHER, id: "a", status: "completed", conclusion: "success", number: 2),
        run_json(NODE, id: "a", status: "completed", conclusion: "failure", number: 1),
      ),
    ])

    When
    latest = Dev::Plan::GithubRuns.new(executor: executor).latest([NODE, OTHER])

    Then
    executor.calls.map { |call| call[:argv] } == [["gh", "api", LISTING]]
    latest.keys == [NODE, OTHER]
    latest.fetch(NODE) == Dev::Plan::Run.new(status: Dev::Plan::Run::Status::InProgress, outcome: nil, url: "https://github.com/d3mlabs/dev/actions/runs/3")
    latest.fetch(OTHER) == Dev::Plan::Run.new(status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Success, url: "https://github.com/d3mlabs/dev/actions/runs/2")
  end

  test "a ref with a run still to end stands on the oldest such run: a second dispatch queued behind the first reads as the first (dev#1106)" do
    Given "a driver restarted in the dispatch window: its second run queued behind the first, which is the one working"
    executor = RecordingPlanExecutor.new([
      listing(
        run_json(NODE, id: "b", status: "queued", number: 3),
        run_json(NODE, id: "a", status: "in_progress", number: 2),
        run_json(NODE, id: "z", status: "completed", conclusion: "failure", number: 1),
      ),
    ])

    When
    run = Dev::Plan::GithubRuns.new(executor: executor).latest([NODE]).fetch(NODE)

    Then
    run == Dev::Plan::Run.new(status: Dev::Plan::Run::Status::InProgress, outcome: nil, url: "https://github.com/d3mlabs/dev/actions/runs/2")
  end

  test "a run named for a ref not asked about, or of another shape, is nobody's; a ref without a run has no entry" do
    Given
    executor = RecordingPlanExecutor.new([
      listing(run_json(OTHER, id: "a", status: "queued"), { display_title: "Deploy", status: "queued", conclusion: nil, html_url: "u" }),
    ])

    Expect
    Dev::Plan::GithubRuns.new(executor: executor).latest([NODE]) == {}
  end

  test "a status of #{status.inspect} with conclusion #{conclusion.inspect} reads as #{expected_status} / #{expected_outcome.inspect}" do
    Given
    executor = RecordingPlanExecutor.new([listing(run_json(NODE, id: "a", status: status, conclusion: conclusion))])

    When
    run = Dev::Plan::GithubRuns.new(executor: executor).latest([NODE]).fetch(NODE)

    Then
    run.status == expected_status
    run.outcome == expected_outcome

    Where
    status        | conclusion  | expected_status                         | expected_outcome
    "queued"      | nil         | Dev::Plan::Run::Status::Queued          | nil
    "waiting"     | nil         | Dev::Plan::Run::Status::Queued          | nil
    "pending"     | nil         | Dev::Plan::Run::Status::Queued          | nil
    "in_progress" | nil         | Dev::Plan::Run::Status::InProgress      | nil
    "completed"   | "success"   | Dev::Plan::Run::Status::Completed       | Dev::Plan::Run::Outcome::Success
    "completed"   | "neutral"   | Dev::Plan::Run::Status::Completed       | Dev::Plan::Run::Outcome::Neutral
    "completed"   | "skipped"   | Dev::Plan::Run::Status::Completed       | Dev::Plan::Run::Outcome::Neutral
    "completed"   | "failure"   | Dev::Plan::Run::Status::Completed       | Dev::Plan::Run::Outcome::Failure
    "completed"   | "cancelled" | Dev::Plan::Run::Status::Completed       | Dev::Plan::Run::Outcome::Failure
  end

  test "refs in two repos read two listings" do
    Given
    executor = RecordingPlanExecutor.new([listing, listing])

    When
    Dev::Plan::GithubRuns.new(executor: executor).latest([NODE, PLAN])

    Then
    executor.calls.map { |call| call[:argv].last } == [
      LISTING,
      "repos/d3mlabs/plans/actions/workflows/dev-plan.yml/runs?event=workflow_dispatch&per_page=100",
    ]
  end

  test "a repo without the plan workflow (HTTP 404) lists no runs: none of its nodes was dispatched there" do
    Given
    executor = RecordingPlanExecutor.new([["", "HTTP 404: Not Found (https://api.github.com/...)", false]])

    Expect
    Dev::Plan::GithubRuns.new(executor: executor).latest([NODE]) == {}
  end

  test "no refs asks GitHub nothing" do
    Given
    executor = RecordingPlanExecutor.new([])

    Expect
    Dev::Plan::GithubRuns.new(executor: executor).latest([]) == {}
    executor.calls.empty?
  end

  test "#{label} raises Error carrying #{words.inspect}" do
    Given
    executor = RecordingPlanExecutor.new([response])

    When
    Dev::Plan::GithubRuns.new(executor: executor).latest([NODE])

    Then
    error = raises(Dev::Plan::GithubRuns::Error)
    error.message.include?(words)

    Where
    label                         | response | words
    "gh missing"                  | ["", "No such file or directory - gh", false] | "brew install gh"
    "gh unauthenticated"          | ["", "To get started with GitHub CLI, please run:  gh auth login", false] | "gh auth login"
    "another gh failure"          | ["", "HTTP 403: rate limited", false] | "HTTP 403"
    "a response missing the runs" | ["{}", "", true] | "unexpected gh api response"
    "a run missing its title"     | ['{"workflow_runs":[{"status":"queued"}]}', "", true] | "unexpected gh api response"
    "a body that is not JSON"     | ["<html>", "", true] | "unexpected gh api response"
  end
end
