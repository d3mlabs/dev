# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/plan_pull_requests"

transform!(RSpock::AST::Transformation)
class Dev::Plan::NodeFactsTest < Minitest::Test
  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/dev")
  end

  # A node as GitHubStore reads one: every fact set.
  def node
    Dev::Plan::Node.new(
      ref: ref("1257"),
      title: "LocalStore over pulled plan files",
      body: Dev::Plan::Body.parse("# LocalStore over pulled plan files\n\nProse.\n", owner_repo: "d3mlabs/dev"),
      closure: Dev::Plan::Closure::Completed,
      labels: %w[held],
      assignees: %w[jpduchesne],
      blocked_by: [ref("1258"), ref("plans#136")],
      pull_request: PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/1300", head: "ai/1257-local-store", merged: true),
      parent: ref("plans#137"),
      sub_issue_count: 2,
      author: "JPDuchesne",
      updated_at: "2026-12-29T03:12:00Z",
    )
  end

  test "of takes a node's facts and the plan's sub-issues; node puts a body back under them and counts the sub-issues" do
    Given "a node the store read, heading a plan of two"
    read = node
    sub_issues = [ref("1"), ref("2")]

    When "taking its facts and making the node again over its body"
    facts = Dev::Plan::NodeFacts.of(read, sub_issues: sub_issues, read_at: "2026-12-29T03:20:14Z")
    again = facts.node(ref: read.ref, body: read.body)

    Then "every fact of the node is the facts', and the node made again carries them all"
    facts.read_at == "2026-12-29T03:20:14Z"
    facts.sub_issues == sub_issues
    %i[title closure labels assignees blocked_by pull_request parent author updated_at].all? { |fact| facts.public_send(fact) == read.public_send(fact) }
    %i[ref title body closure labels assignees blocked_by pull_request parent sub_issue_count author updated_at]
      .all? { |fact| again.public_send(fact) == read.public_send(fact) }

    Cleanup
    nil
  end

  test "to_h and from_h round-trip the facts through strings, booleans, nulls and lists alone" do
    Given
    facts = Dev::Plan::NodeFacts.of(node, sub_issues: [ref("1")], read_at: "2026-12-29T03:20:14Z")

    When
    hash = facts.to_h

    Then "the mapping is the header's vocabulary and reads back equal"
    hash == {
      "read_at" => "2026-12-29T03:20:14Z",
      "title" => "LocalStore over pulled plan files",
      "state" => "closed",
      "state_reason" => "completed",
      "labels" => ["held"],
      "assignees" => ["jpduchesne"],
      "parent" => "d3mlabs/plans#137",
      "blocked_by" => ["d3mlabs/dev#1258", "d3mlabs/plans#136"],
      "sub_issues" => ["d3mlabs/dev#1"],
      "pull_request" => {
        "url" => "https://github.com/d3mlabs/dev/pull/1300",
        "ref" => "d3mlabs/dev#1300",
        "head" => "ai/1257-local-store",
        "title" => "ai/1257-local-store",
        "state" => "merged",
        "merged" => true,
        "mergeable" => "mergeable",
        "checks" => "success",
        "labels" => [],
        "patch_comment" => nil,
        "head_commit" => nil,
        "rework" => nil,
      },
      "author" => "JPDuchesne",
      "updated_at" => "2026-12-29T03:12:00Z",
    }
    Dev::Plan::NodeFacts.from_h(hash) == facts
    # A block a dev before dev#1338 wrote has no rework keys: it reads back the same.
    Dev::Plan::NodeFacts.from_h(hash.merge("pull_request" => hash.fetch("pull_request").reject { |key, _| %w[head_commit rework].include?(key) })) == facts

    Cleanup
    nil
  end

  # dev#1338: the rework facts a 💥/❌ PR was read with ride the block
  # and read back — a board over pulled files derives the verdict the
  # driver did.
  test "a PR's head commit and rework count are written under it and read back" do
    Given
    pull_request = PlanPullRequests.pull_request(
      url: "https://github.com/d3mlabs/dev/pull/1300", head: "ai/1257-local-store", checks: Dev::Plan::PullRequest::Checks::Failure,
      head_commit: Dev::Plan::HeadCommit.new(author: "JPDuchesne", pass: true),
      rework: Dev::Plan::ReworkCount.new(passes: 1, spent: false, comment_id: 55, comment_url: "https://github.com/d3mlabs/dev/pull/1300#issuecomment-55"),
    )
    leaf = Dev::Plan::Node.new(ref: ref("3"), title: "Leaf", body: Dev::Plan::Body.parse("# Leaf\n", owner_repo: "d3mlabs/dev"), pull_request: pull_request)
    facts = Dev::Plan::NodeFacts.of(leaf, sub_issues: [], read_at: "2026-12-29T03:20:14Z")

    When
    hash = facts.to_h

    Then
    hash.dig("pull_request", "head_commit") == { "author" => "JPDuchesne", "pass" => true }
    hash.dig("pull_request", "rework") == { "passes" => 1, "spent" => false, "comment_id" => 55, "comment_url" => "https://github.com/d3mlabs/dev/pull/1300#issuecomment-55" }
    Dev::Plan::NodeFacts.from_h(hash) == facts
    Dev::Plan::NodeFacts.from_h(hash).node(ref: leaf.ref, body: leaf.body).pull_request == pull_request
  end

  test "an open leaf without a PR writes `open`, a null reason and a null PR, and reads back" do
    Given
    leaf = Dev::Plan::Node.new(ref: ref("3"), title: "Leaf", body: Dev::Plan::Body.parse("# Leaf\n", owner_repo: "d3mlabs/dev"))
    facts = Dev::Plan::NodeFacts.of(leaf, sub_issues: [], read_at: "2026-12-29T03:20:14Z")

    Expect
    facts.to_h.slice("state", "state_reason", "parent", "pull_request", "updated_at") ==
      { "state" => "open", "state_reason" => nil, "parent" => nil, "pull_request" => nil, "updated_at" => nil }
    Dev::Plan::NodeFacts.from_h(facts.to_h) == facts
    facts.node(ref: leaf.ref, body: leaf.body).open?

    Cleanup
    nil
  end

  test "from_h refuses a mapping of another shape (#{label}) as MalformedError" do
    Given
    hash = Dev::Plan::NodeFacts.of(node, sub_issues: [], read_at: "2026-12-29T03:20:14Z").to_h.merge(change)

    When
    error = assert_raises(Dev::Plan::NodeFacts::MalformedError) { Dev::Plan::NodeFacts.from_h(hash) }

    Then
    error.message.include?(said)

    Where
    label                       | change                                           | said
    "a list as null"            | { "labels" => nil }                              | "not a list"
    "a list as a word"          | { "sub_issues" => "d3mlabs/dev#1" }              | "not a list"
    "a bare ref"                | { "parent" => "137" }                            | "not an issue reference"
    "a state dev never writes"  | { "state" => "gone" }                            | "neither open nor closed"
    "a closed issue, no reason" | { "state_reason" => nil }                        | "key not found"
    "a PR as a word"            | { "pull_request" => "merged" }                   | "not a mapping"
    "a checks value nothing reads" | { "pull_request" => { "url" => "u", "ref" => "d3mlabs/dev#1", "head" => "h", "title" => "t", "state" => "open", "merged" => false, "mergeable" => "mergeable", "checks" => "green", "labels" => [], "patch_comment" => nil } } | "green"
    "a head commit as a word"   | { "pull_request" => { "url" => "u", "ref" => "d3mlabs/dev#1", "head" => "h", "title" => "t", "state" => "open", "merged" => false, "mergeable" => "mergeable", "checks" => "success", "labels" => [], "patch_comment" => nil, "head_commit" => "dev" } } | "not a mapping"
    "a rework count as a word"  | { "pull_request" => { "url" => "u", "ref" => "d3mlabs/dev#1", "head" => "h", "title" => "t", "state" => "open", "merged" => false, "mergeable" => "mergeable", "checks" => "success", "labels" => [], "patch_comment" => nil, "rework" => 2 } } | "not a mapping"
  end

  test "from_h refuses a mapping with a key missing as MalformedError" do
    Given
    hash = Dev::Plan::NodeFacts.of(node, sub_issues: [], read_at: "2026-12-29T03:20:14Z").to_h.reject { |key, _| key == "title" }

    Expect
    assert_raises(Dev::Plan::NodeFacts::MalformedError) { Dev::Plan::NodeFacts.from_h(hash) }.message.include?("title")

    Cleanup
    nil
  end
end
