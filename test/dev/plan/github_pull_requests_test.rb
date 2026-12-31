# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "json"

# Records gh invocations and replays canned responses (GithubIssuesTest's).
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

transform!(RSpock::AST::Transformation)
class Dev::Plan::GithubPullRequestsTest < Minitest::Test
  URL = "https://github.com/d3mlabs/demo/pull/12"

  def pr_json(number: 12, head: "ai/5-thing", base: "main", body: "Implements it.", merged_at: nil)
    JSON.generate(
      number: number, html_url: "https://github.com/d3mlabs/demo/pull/#{number}", head: { ref: head }, base: { ref: base }, title: "Thing",
      body: body, merged_at: merged_at,
    )
  end

  test "find_open lists the repo's open PRs on the head and reads the first; none is nil" do
    Given
    executor = RecordingPlanExecutor.new([["[#{pr_json}]", "", true], ["[]", "", true]])
    pull_requests = Dev::Plan::GithubPullRequests.new(executor: executor)

    When
    found = pull_requests.find_open("d3mlabs/demo", head: "ai/5-thing")
    missing = pull_requests.find_open("d3mlabs/demo", head: "ai/6-other")

    Then
    found.number == 12
    found.head == "ai/5-thing"
    found.html_url == URL
    missing.nil?
    executor.calls.fetch(0)[:argv] == ["gh", "api", "repos/d3mlabs/demo/pulls?state=open&head=d3mlabs:ai/5-thing"]
  end

  test "open POSTs title, body, head and base on stdin and returns the PR as created" do
    Given
    executor = RecordingPlanExecutor.new([[pr_json, "", true]])

    When
    detail = Dev::Plan::GithubPullRequests.new(executor: executor).open(
      "d3mlabs/demo", head: "ai/5-thing", base: "main", title: "Thing", body: "Implements it.",
    )

    Then
    detail.html_url == URL
    executor.calls.fetch(0)[:argv] == ["gh", "api", "-X", "POST", "--input", "-", "repos/d3mlabs/demo/pulls"]
    JSON.parse(executor.calls.fetch(0)[:stdin]) == { "title" => "Thing", "body" => "Implements it.", "head" => "ai/5-thing", "base" => "main" }
  end

  test "update_body PATCHes the body and request_reviewers POSTs the logins" do
    Given
    executor = RecordingPlanExecutor.new([["{}", "", true], ["{}", "", true]])
    pull_requests = Dev::Plan::GithubPullRequests.new(executor: executor)

    When
    pull_requests.update_body("d3mlabs/demo", 12, body: "fresh")
    pull_requests.request_reviewers("d3mlabs/demo", 12, logins: ["JPDuchesne"])

    Then
    executor.calls.map { |call| [call[:argv], JSON.parse(call[:stdin])] } == [
      [["gh", "api", "-X", "PATCH", "--input", "-", "repos/d3mlabs/demo/pulls/12"], { "body" => "fresh" }],
      [["gh", "api", "-X", "POST", "--input", "-", "repos/d3mlabs/demo/pulls/12/requested_reviewers"], { "reviewers" => ["JPDuchesne"] }],
    ]
  end

  test "fetch reads a PR by its page URL and diff asks for the diff media type" do
    Given
    executor = RecordingPlanExecutor.new([[pr_json(body: "Summary here.", base: "ai/4-base"), "", true], ["diff --git a/x b/x\n", "", true]])
    pull_requests = Dev::Plan::GithubPullRequests.new(executor: executor)

    When
    detail = pull_requests.fetch(URL)
    diff = pull_requests.diff(URL)

    Then "the base the PR targets is read too — what a rework rebases onto (dev#1333)"
    detail.body == "Summary here."
    detail.base == "ai/4-base"
    !detail.merged
    diff == "diff --git a/x b/x\n"
    executor.calls.fetch(0)[:argv] == ["gh", "api", "repos/d3mlabs/demo/pulls/12"]
    executor.calls.fetch(1)[:argv] == ["gh", "api", "-H", "Accept: application/vnd.github.diff", "repos/d3mlabs/demo/pulls/12"]
  end

  test "a PR with a merged_at reads as merged — the fact apply-workflows refuses on (dev#1181)" do
    Given
    executor = RecordingPlanExecutor.new([[pr_json(merged_at: "2026-12-25T10:00:00Z"), "", true]])

    Expect
    Dev::Plan::GithubPullRequests.new(executor: executor).fetch(URL).merged
  end

  test "a URL that is not a PR page raises MalformedUrlError before any call" do
    Given
    executor = RecordingPlanExecutor.new([])

    When
    Dev::Plan::GithubPullRequests.new(executor: executor).diff("https://github.com/d3mlabs/demo/issues/12")

    Then
    raises Dev::Plan::GithubPullRequests::MalformedUrlError
    executor.calls.empty?
  end

  test "#{label} raises Error, carrying gh's words when gh failed" do
    Given
    executor = RecordingPlanExecutor.new([response])

    Expect
    assert_raises(Dev::Plan::GithubPullRequests::Error) { Dev::Plan::GithubPullRequests.new(executor: executor).fetch(URL) }.message.include?(words)

    Where
    label                          | response | words
    "a gh failure"                 | ["", "HTTP 404: Not Found", false] | "HTTP 404"
    "a response missing a field"   | ["{}", "", true]                   | "unexpected gh api response"
  end

  test "#{verb} on a response missing a PR field raises the typed error" do
    Given
    executor = RecordingPlanExecutor.new([[response, "", true]])

    When
    Dev::Plan::GithubPullRequests.new(executor: executor).public_send(verb, "d3mlabs/demo", **options)

    Then
    error = raises(Dev::Plan::GithubPullRequests::Error)
    error.message.include?("unexpected gh api response")

    Where
    verb       | response | options
    :find_open | '[{"number":5}]' | { head: "ai/12-x" }
    :open      | "{}" | { head: "ai/12-x", base: "main", title: "T", body: "B" }
  end
end
