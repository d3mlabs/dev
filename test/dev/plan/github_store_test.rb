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

  # A PR object as the query's `closedByPullRequestsReferences` returns
  # it — GitHub's vocabulary: `mergeable` MERGEABLE / CONFLICTING /
  # UNKNOWN, the head commit's `statusCheckRollup` with its state, or
  # null on a commit with no checks, the PR's labels by name, and its body.
  def pr_json(number, head:, state: "OPEN", merged: false, repo: "d3mlabs/dev", mergeable: "MERGEABLE", rollup: "SUCCESS", labels: [], body: "")
    {
      "number" => number, "title" => "PR #{number}", "url" => "https://github.com/#{repo}/pull/#{number}", "body" => body,
      "merged" => merged, "state" => state, "headRefName" => head, "mergeable" => mergeable,
      "repository" => { "nameWithOwner" => repo },
      "labels" => { "nodes" => labels.map { |name| { "name" => name } } },
      "commits" => { "nodes" => [{ "commit" => { "statusCheckRollup" => rollup.nil? ? nil : { "state" => rollup } } }] },
    }
  end

  # `rateLimit` blocks as GitHub answered them on 2026-12-29 — captured
  # samples, never a round number written in (plans#136): the plan query
  # on d3mlabs/plans#136, then the open-plans page on d3mlabs/plans and the
  # plan query on d3mlabs/dev#1246 that followed it within one hour.
  PLAN_RATE_LIMIT = { "cost" => 44, "remaining" => 4823, "resetAt" => "2026-12-29T13:12:34Z" }.freeze
  OPEN_PLANS_RATE_LIMIT = { "cost" => 1, "remaining" => 4377, "resetAt" => "2026-12-29T12:22:35Z" }.freeze
  NEXT_PLAN_RATE_LIMIT = { "cost" => 44, "remaining" => 4333, "resetAt" => "2026-12-29T12:22:35Z" }.freeze

  def plan_response(root, nodes, has_next: false, rate_limit: PLAN_RATE_LIMIT)
    root = root.merge("subIssues" => { "pageInfo" => { "hasNextPage" => has_next }, "nodes" => nodes })
    [JSON.generate("data" => { "rateLimit" => rate_limit, "repository" => { "issue" => root } }), "", true]
  end

  def open_plans_response(numbers_and_parents, cursor, rate_limit: OPEN_PLANS_RATE_LIMIT)
    nodes = numbers_and_parents.map { |(n, parent)| { "number" => n, "parent" => parent && { "number" => parent } } }
    issues = { "pageInfo" => { "hasNextPage" => !cursor.nil?, "endCursor" => cursor }, "nodes" => nodes }
    [JSON.generate("data" => { "rateLimit" => rate_limit, "repository" => { "issues" => issues } }), "", true]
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
        pr_json(8, head: "ai/7-old", state: "CLOSED"),
        pr_json(9, head: "ai/7-leaf", state: "MERGED", merged: true, mergeable: "UNKNOWN", rollup: nil),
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
    JSON.parse(call[:stdin])["query"].include?("rateLimit { cost remaining resetAt }")
    JSON.parse(call[:stdin])["query"].include?("subIssues(first: 100)")
    JSON.parse(call[:stdin])["query"].include?("closedByPullRequestsReferences(first: 20, includeClosedPrs: true)")
    JSON.parse(call[:stdin])["query"].include?("mergeable")
    JSON.parse(call[:stdin])["query"].include?("commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }")
    JSON.parse(call[:stdin])["query"].include?("labels(first: 20) { nodes { name } }")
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
    node.pull_request == Dev::Plan::PullRequest.new(
      url: "https://github.com/d3mlabs/dev/pull/9", ref: ref("dev#9"), head: "ai/7-leaf", title: "PR 9", merged: true,
      mergeable: Dev::Plan::PullRequest::Mergeability::Unknown, checks: Dev::Plan::PullRequest::Checks::None, labels: [],
    )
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
      pr_json(1, head: "ai/5-a", state: "CLOSED"),
      pr_json(2, head: "fix/other"),
      pr_json(3, head: "human", state: "MERGED", merged: true),
      pr_json(4, head: "ai/5-b"),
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

  # dev#1180: the PR's mergeability and checks ride the same query as the
  # PR — GitHub's `mergeable` and the head commit's `statusCheckRollup`,
  # null on a commit with no checks, which counts as green (`none`).
  test "an open PR reads GitHub's mergeable #{mergeable} and rollup #{rollup.inspect} as #{expected_mergeable.serialize} / #{expected_checks.serialize}" do
    Given
    pr = pr_json(30, head: "ai/5-x", mergeable: mergeable, rollup: rollup)
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(5, "closedByPullRequestsReferences" => { "nodes" => [pr] }), [])])

    When
    pull_request = Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#5")).root.pull_request

    Then
    pull_request.ref == ref("dev#30")
    pull_request.title == "PR 30"
    pull_request.mergeable == expected_mergeable
    pull_request.checks == expected_checks
    pull_request.base? == base

    Where
    mergeable     | rollup    | expected_mergeable                                | expected_checks                          | base
    "MERGEABLE"   | "SUCCESS" | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Success  | true
    "MERGEABLE"   | nil       | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::None     | true
    "MERGEABLE"   | "PENDING" | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Pending  | false
    "MERGEABLE"   | "EXPECTED" | Dev::Plan::PullRequest::Mergeability::Mergeable  | Dev::Plan::PullRequest::Checks::Pending  | false
    "MERGEABLE"   | "FAILURE" | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Failure  | false
    "MERGEABLE"   | "ERROR"   | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Failure  | false
    "CONFLICTING" | "SUCCESS" | Dev::Plan::PullRequest::Mergeability::Conflicting | Dev::Plan::PullRequest::Checks::Success  | false
    "UNKNOWN"     | "SUCCESS" | Dev::Plan::PullRequest::Mergeability::Unknown     | Dev::Plan::PullRequest::Checks::Success  | false
  end

  # dev#1181: the PR's labels and body ride the same query; `workflows-patch`
  # on a mergeable, green PR makes it no base until an operator pushes the
  # patch, and the body's pointer names the comment holding it.
  test "an open PR's labels and patch pointer are read with it; `workflows-patch` makes a mergeable green PR no base" do
    Given
    comment = "https://github.com/d3mlabs/dev/issues/5#issuecomment-99"
    body = "Implements it.\n\n#{Dev::Plan::WorkflowsPatch.pointer(comment)}\n\nCloses #5\n"
    pr = pr_json(30, head: "ai/5-x", labels: ["workflows-patch", "enhancement"], body: body)
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(5, "closedByPullRequestsReferences" => { "nodes" => [pr] }), [])])

    When
    pull_request = Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#5")).root.pull_request

    Then
    JSON.parse(executor.calls.fetch(0)[:stdin])["query"].include?("number title url body merged state headRefName mergeable")
    pull_request.labels == ["workflows-patch", "enhancement"]
    pull_request.workflows_patch?
    pull_request.patch_comment == comment
    pull_request.base? == false
    pull_request.standing == Dev::Plan::PullRequest::Standing::Patch
  end

  test "a PR body without the pointer (ai-flow's, a hand's) reads no patch comment" do
    Given
    pr = pr_json(30, head: "ai/5-x", body: "Implements it.")
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(5, "closedByPullRequestsReferences" => { "nodes" => [pr] }), [])])

    Expect
    Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#5")).root.pull_request.patch_comment.nil?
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
    executor = RecordingGraphqlExecutor.new([[JSON.generate("data" => { "rateLimit" => PLAN_RATE_LIMIT, "repository" => { "issue" => nil } }), "", true]])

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
    "any other gh failure"      | JSON.generate("errors" => [{ "type" => "SERVICE_UNAVAILABLE", "message" => "slow down" }]) | "" | "slow down"
    "a non-JSON answer"         | "<html>" | "502" | "502"
  end

  test "#{label} is the store's RateLimitedError, with the reset gh's rate_limit resource names (dev#1222)" do
    Given "a refused query, then the REST rate_limit answer"
    executor = RecordingGraphqlExecutor.new([[out, err, false], [JSON.generate("resources" => { "graphql" => { "reset" => 1_798_545_569 } }), "", true]])

    When
    error = assert_raises(Dev::Plan::Store::RateLimitedError) { Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#1")) }

    Then "the reset is the resource's instant; the message is gh's; the second call was the REST read"
    error.resets_at == Time.at(1_798_545_569).utc
    error.message == message
    executor.calls.fetch(1).fetch(:argv) == ["gh", "api", "rate_limit"]

    Where
    label                            | out                                                                       | err                                                  | message
    "gh's stderr saying so"          | ""                                                                        | "gh: API rate limit exceeded for user ID 2636122."   | "gh: API rate limit exceeded for user ID 2636122."
    "a RATE_LIMITED GraphQL error"   | JSON.generate("errors" => [{ "type" => "RATE_LIMITED", "message" => "API rate limit exceeded" }]) | "" | "API rate limit exceeded"
  end

  test "a rate limit whose reset cannot be read — #{label} — is one minute from now (dev#1222)" do
    Given "a refused query, and a REST read that answers nothing usable"
    executor = RecordingGraphqlExecutor.new([["", "gh: API rate limit exceeded for user ID 1.", false], rest])
    before = Time.now

    When
    error = assert_raises(Dev::Plan::Store::RateLimitedError) { Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#1")) }

    Then
    (error.resets_at - before).between?(Dev::Plan::GitHubStore::RATE_LIMIT_FALLBACK, Dev::Plan::GitHubStore::RATE_LIMIT_FALLBACK + 5)

    Where
    label                    | rest
    "the REST read refused"  | ["", "gh: API rate limit exceeded", false]
    "a non-JSON answer"      | ["<html>", "", true]
    "no reset in the answer" | [JSON.generate("resources" => {}), "", true]
  end

  test "a response of an unexpected shape (#{label}) is the store's Error naming the surprise" do
    Given
    executor = RecordingGraphqlExecutor.new([[JSON.generate(body), "", true]])

    Expect
    assert_raises(Dev::Plan::GitHubStore::Error) { read.call(Dev::Plan::GitHubStore.new(executor: executor)) }.message.start_with?("unexpected gh api response")

    Where
    label                          | body                                                        | read
    "no data object"               | { "errors" => [] }                                          | ->(store) { store.fetch(Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 1)) }
    "an issue without subIssues"   | { "data" => { "rateLimit" => PLAN_RATE_LIMIT, "repository" => { "issue" => { "number" => 1 } } } } | ->(store) { store.fetch(Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 1)) }
    "issues without nodes"         | { "data" => { "rateLimit" => OPEN_PLANS_RATE_LIMIT, "repository" => { "issues" => {} } } } | ->(store) { store.open_plans("d3mlabs/plans") }
    "an answer without rateLimit"  | { "data" => { "repository" => { "issue" => { "number" => 1 } } } } | ->(store) { store.fetch(Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 1)) }
    "a rateLimit without a reset"  | { "data" => { "rateLimit" => { "cost" => 44, "remaining" => 4823 }, "repository" => { "issue" => { "number" => 1 } } } } | ->(store) { store.fetch(Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 1)) }
    "a rateLimit whose reset is no instant" | { "data" => { "rateLimit" => { "cost" => 44, "remaining" => 4823, "resetAt" => "soon" }, "repository" => { "issue" => { "number" => 1 } } } } | ->(store) { store.fetch(Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 1)) }
  end

  # plans#136: every query's own `rateLimit` answer is the meter — the REST
  # resource lags it by minutes — summed over a pass, the latest remaining
  # and reset kept, and cleared at the next pass's start.
  test "the meter sums a pass's costs over several reads and keeps the latest remaining and reset; reset starts the next pass at zero" do
    Given "a meter shared with the store, and the answers of one pass — an open-plans page then a plan — and of the next"
    meter = Dev::Plan::ReadMeter.new
    executor = RecordingGraphqlExecutor.new([
      open_plans_response([[1, nil]], nil),
      plan_response(issue_json(1), [], rate_limit: NEXT_PLAN_RATE_LIMIT),
      plan_response(issue_json(1), []),
    ])
    store = Dev::Plan::GitHubStore.new(executor: executor, meter: meter)
    before = meter.budget

    When "one pass reads twice; the meter is reset; the next pass reads once"
    store.open_plans("d3mlabs/plans")
    store.fetch(ref("plans#1"))
    first_pass = meter.budget
    meter.reset
    cleared = meter.budget
    store.fetch(ref("plans#1"))
    second_pass = meter.budget

    Then "nothing before a read; the first pass's cost is the sum, its remaining and reset the last answer's; the reset clears the sum alone"
    before.nil?
    first_pass == Dev::Plan::ReadMeter::Budget.new(cost: 45, remaining: 4333, resets_at: Time.utc(2026, 12, 29, 12, 22, 35))
    cleared == Dev::Plan::ReadMeter::Budget.new(cost: 0, remaining: 4333, resets_at: Time.utc(2026, 12, 29, 12, 22, 35))
    second_pass == Dev::Plan::ReadMeter::Budget.new(cost: 44, remaining: 4823, resets_at: Time.utc(2026, 12, 29, 13, 12, 34))
    executor.calls.all? { |call| JSON.parse(call[:stdin])["query"].include?("rateLimit { cost remaining resetAt }") }
  end

  test "a rate limit met after an answer has been seen takes its reset from that answer; the REST resource is never asked (plans#136)" do
    Given "a plan read, then a refused one"
    executor = RecordingGraphqlExecutor.new([
      plan_response(issue_json(1), [], rate_limit: NEXT_PLAN_RATE_LIMIT),
      ["", "gh: API rate limit exceeded for user ID 2636122.", false],
    ])
    store = Dev::Plan::GitHubStore.new(executor: executor)
    store.fetch(ref("plans#1"))

    When
    error = assert_raises(Dev::Plan::Store::RateLimitedError) { store.fetch(ref("plans#1")) }

    Then
    error.resets_at == Time.utc(2026, 12, 29, 12, 22, 35)
    executor.calls.size == 2
    executor.calls.none? { |call| call[:argv] == ["gh", "api", "rate_limit"] }
  end

  test "more sub-issues than one page is the TooLargeError" do
    Given
    executor = RecordingGraphqlExecutor.new([plan_response(issue_json(1), [], has_next: true)])

    Expect
    assert_raises(Dev::Plan::GitHubStore::TooLargeError) { Dev::Plan::GitHubStore.new(executor: executor).fetch(ref("plans#1")) }.message == "d3mlabs/plans#1 has more than 100 sub-issues"
  end

  test "open_plans pages through the repo's open issues and keeps the parentless ones; every page asks rateLimit" do
    Given
    executor = RecordingGraphqlExecutor.new([open_plans_response([[1, nil], [2, 1]], "c1"), open_plans_response([[3, nil]], nil)])

    When
    roots = Dev::Plan::GitHubStore.new(executor: executor).open_plans("d3mlabs/plans")

    Then
    roots == [ref("plans#1"), ref("plans#3")]
    executor.calls.map { |call| JSON.parse(call[:stdin])["variables"]["after"] } == [nil, "c1"]
    executor.calls.all? { |call| JSON.parse(call[:stdin])["query"].include?("rateLimit { cost remaining resetAt }") }
  end
end
