# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "json"

# Records gh invocations and replays canned responses — a real CommandLine
# subclass, since the store's typed seam takes one.
class RecordingGraphqlExecutor < Dev::Plan::CommandLine
  attr_reader :calls

  def initialize(responses)
    super()
    @responses = responses
    @calls = []
  end

  def capture(*argv, stdin: nil)
    @calls << { argv: argv, stdin: stdin }
    @responses.shift || ["", "unexpected call: #{argv.inspect}", false]
  end
end unless defined?(RecordingGraphqlExecutor)

transform!(RSpock::AST::Transformation)
class Dev::Plan::GitHubStoreTest < Minitest::Test
  # An issue object as the GraphQL query returns it; `overrides` replace
  # top-level fields.
  def issue_json(number, repo: "d3mlabs/plans", **overrides)
    {
      "number" => number, "title" => "Issue #{number}", "body" => "# Issue #{number}\n", "state" => "OPEN",
      "stateReason" => nil, "updatedAt" => "2026-12-19T09:15:02Z", "author" => { "login" => "maintainer" },
      "repository" => { "nameWithOwner" => repo },
      "labels" => { "nodes" => [] }, "assignees" => { "nodes" => [] }, "parent" => nil,
      "subIssuesSummary" => { "total" => 0 },
      "blockedBy" => { "pageInfo" => { "hasNextPage" => false }, "nodes" => [] },
      "closedByPullRequestsReferences" => { "nodes" => [] },
    }.merge(overrides)
  end

  def plan_response(root, nodes, has_next: false)
    root = root.merge("subIssues" => { "pageInfo" => { "hasNextPage" => has_next }, "nodes" => nodes })
    [JSON.generate("data" => { "repository" => { "issue" => root } }), "", true]
  end

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/plans")
  end

  test "fetch posts one GraphQL query for the plan and maps the root and its sub-issues to nodes" do
    Given "a plan whose sub-issue carries every kind of fact"
    child = issue_json(
      7, repo: "d3mlabs/dev", "state" => "CLOSED", "stateReason" => "COMPLETED",
      "labels" => { "nodes" => [{ "name" => "manual" }, { "name" => "held" }] },
      "assignees" => { "nodes" => [{ "login" => "me" }] },
      "parent" => { "number" => 1, "repository" => { "nameWithOwner" => "d3mlabs/plans" } },
      "subIssuesSummary" => { "total" => 2 },
      "blockedBy" => { "pageInfo" => { "hasNextPage" => false }, "nodes" => [{ "number" => 3, "repository" => { "nameWithOwner" => "d3mlabs/ai-flow" } }] },
      "closedByPullRequestsReferences" => { "nodes" => [
        { "url" => "https://github.com/d3mlabs/dev/pull/8", "merged" => false, "state" => "CLOSED", "headRefName" => "ai/7-old" },
        { "url" => "https://github.com/d3mlabs/dev/pull/9", "merged" => true, "state" => "MERGED", "headRefName" => "ai/7-leaf" },
      ] },
    )
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(1, "subIssuesSummary" => { "total" => 1 }), [child])])
    store = Dev::Plan::GitHubStore.new(executor: executor)

    When
    plan = store.fetch(ref("plans#1"))

    Then "the call is gh api graphql with the query and variables on stdin; the plan is the root and its nodes, every fact mapped"
    call = executor.calls.fetch(0)
    call[:argv] == ["gh", "api", "graphql", "--input", "-"]
    JSON.parse(call[:stdin])["variables"] == { "owner" => "d3mlabs", "name" => "plans", "number" => 1 }
    JSON.parse(call[:stdin])["query"].include?("subIssues(first: 100)")
    plan.ref == ref("plans#1")
    plan.root.sub_issue_count == 1
    node = plan.node(ref("dev#7"))
    node.title == "Issue 7"
    node.closure == Dev::Plan::Closure::Completed
    node.manual?
    node.held?
    node.assignees == ["me"]
    node.parent == ref("plans#1")
    node.sub_plan?
    node.blocked_by == [ref("ai-flow#3")]
    node.pull_request == Dev::Plan::PullRequest.new(url: "https://github.com/d3mlabs/dev/pull/9", head: "ai/7-leaf", merged: true)
    node.author == "maintainer"
    node.updated_at == "2026-12-19T09:15:02Z"
  end

  test "a deleted account's issue has a null author, read as the ghost (\"\")" do
    Given
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(1, "author" => nil), [])])

    Expect
    Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#1")).root.author == ""
  end

  test "a closed issue reads as #{closure.inspect} when its reason is #{reason.inspect}" do
    Given
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(1, "state" => state, "stateReason" => reason), [])])

    Expect
    Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#1")).root.closure.equal?(closure)

    Where
    state    | reason        | closure
    "OPEN"   | nil           | nil
    "CLOSED" | "COMPLETED"   | Dev::Plan::Closure::Completed
    "CLOSED" | nil           | Dev::Plan::Closure::Completed
    "CLOSED" | "NOT_PLANNED" | Dev::Plan::Closure::NotPlanned
    "CLOSED" | "DUPLICATE"   | Dev::Plan::Closure::NotPlanned
  end

  test "the pass's PR is the one on the node's ai/<n>- branch; else a merged one; else the first open; a closed unmerged one never" do
    Given
    prs = [
      { "url" => "https://github.com/d3mlabs/dev/pull/1", "merged" => false, "state" => "CLOSED", "headRefName" => "ai/5-a" },
      { "url" => "https://github.com/d3mlabs/dev/pull/2", "merged" => false, "state" => "OPEN", "headRefName" => "fix/other" },
      { "url" => "https://github.com/d3mlabs/dev/pull/3", "merged" => true, "state" => "MERGED", "headRefName" => "human" },
      { "url" => "https://github.com/d3mlabs/dev/pull/4", "merged" => false, "state" => "OPEN", "headRefName" => "ai/5-b" },
    ]
    picks = prs_subsets.map do |subset|
      executor = RecordingGraphqlExecutor.new([plan_response(issue_json(5, "closedByPullRequestsReferences" => { "nodes" => subset.map { |i| prs[i] } }), [])])
      Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#5")).root.pull_request&.url
    end

    Expect
    picks == expected

    Where
    prs_subsets | expected
    [[0, 1, 2, 3], [1, 2], [1], [0], []] | ["https://github.com/d3mlabs/dev/pull/4", "https://github.com/d3mlabs/dev/pull/3", "https://github.com/d3mlabs/dev/pull/2", nil, nil]
  end

  test "a ref GitHub answers NOT_FOUND for is the store's UnreadableError" do
    Given
    body = JSON.generate("data" => { "repository" => { "issue" => nil } }, "errors" => [{ "type" => "NOT_FOUND", "message" => "Could not resolve to an Issue" }])
    executor = RecordingGraphqlExecutor.new([[body, "gh: Could not resolve", false]])

    Expect
    error = assert_raises(Dev::Plan::Store::UnreadableError) { Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#404")) }
    error.message == "Could not resolve to an Issue"
  end

  test "a repository that resolves with a nil issue is unreadable too" do
    Given
    executor = RecordingGraphqlExecutor.new([[JSON.generate("data" => { "repository" => { "issue" => nil } }), "", true]])

    Expect
    assert_raises(Dev::Plan::Store::UnreadableError) { Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#404")) }.message == "d3mlabs/plans#404 cannot be read"
  end

  test "#{label} is the store's Error, with the hint" do
    Given
    executor = RecordingGraphqlExecutor.new([[out, err, false]])

    Expect
    assert_raises(Dev::Plan::GitHubStore::Error) { Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#1")) }.message.include?(hint)

    Where
    label                       | out                                                        | err                                | hint
    "a missing gh"              | ""                                                         | "No such file or directory - gh"   | "brew install gh"
    "an unauthenticated gh"     | ""                                                         | "To get started, run: gh auth login" | "gh auth login"
    "any other gh failure"      | JSON.generate("errors" => [{ "type" => "RATE_LIMITED", "message" => "slow down" }]) | "" | "slow down"
    "a non-JSON answer"         | "<html>" | "502" | "502"
  end

  test "a response of an unexpected shape (#{label}) is the store's Error naming the surprise" do
    Given
    executor = RecordingGraphqlExecutor.new([[JSON.generate(body), "", true]])

    Expect
    assert_raises(Dev::Plan::GitHubStore::Error) { read.call(Dev::Plan::GitHubStore.new(executor: executor)) }.message.start_with?("unexpected gh api response")

    Where
    label                          | body                                                        | read
    "no data object"               | { "errors" => [] }                                          | ->(store) { store.fetch(Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 1)) }
    "an issue without subIssues"   | { "data" => { "repository" => { "issue" => { "number" => 1 } } } } | ->(store) { store.fetch(Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 1)) }
    "issues without nodes"         | { "data" => { "repository" => { "issues" => {} } } } | ->(store) { store.open_plans("d3mlabs/plans") }
  end

  test "more sub-issues than one page is the TooLargeError" do
    Given
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(1), [], has_next: true)])

    Expect
    assert_raises(Dev::Plan::GitHubStore::TooLargeError) { Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#1")) }.message == "d3mlabs/plans#1 has more than 100 sub-issues"
  end

  test "open_plans pages through the repo's open issues and keeps the parentless ones" do
    Given
    page = lambda do |numbers, cursor|
      nodes = numbers.map { |(n, parent)| { "number" => n, "parent" => parent && { "number" => parent } } }
      [JSON.generate("data" => { "repository" => { "issues" => { "pageInfo" => { "hasNextPage" => !cursor.nil?, "endCursor" => cursor }, "nodes" => nodes } } }), "", true]
    end
    executor = RecordingGraphqlExecutor.new([page.call([[1, nil], [2, 1]], "c1"), page.call([[3, nil]], nil)])

    When
    roots = Dev::Plan::GitHubStore.new(executor: executor).open_plans("d3mlabs/plans")

    Then
    roots == [ref("plans#1"), ref("plans#3")]
    executor.calls.map { |call| JSON.parse(call[:stdin])["variables"]["after"] } == [nil, "c1"]
  end
end
