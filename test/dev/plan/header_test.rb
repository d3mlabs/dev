# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/plan_pull_requests"

transform!(RSpock::AST::Transformation)
class Dev::Plan::HeaderTest < Minitest::Test
  test "split parses the ai-flow header and returns the body" do
    Given "a linked plan file's content"
    content = "<!-- ai-flow\nissue: d3mlabs/cellbound-3d#123\nsynced_at: 2026-07-13T17:41:02Z\n-->\n# Plan title\nbody\n"

    When "splitting it"
    header, body = Dev::Plan::Header.split(content)

    Then "the header fields and body are extracted"
    header.owner_repo == "d3mlabs/cellbound-3d"
    header.number == 123
    header.synced_at == "2026-07-13T17:41:02Z"
    header.issue_ref == "d3mlabs/cellbound-3d#123"
    body == "# Plan title\nbody\n"

    Cleanup
    nil
  end

  test "split returns a nil header for an unlinked plan" do
    Given "content without an ai-flow header"
    content = "# Just a draft\n"

    When "splitting it"
    header, body = Dev::Plan::Header.split(content)

    Then "there is no header and the body is untouched"
    header.nil?
    body == content

    Cleanup
    nil
  end

  test "render round-trips through split" do
    Given "a header"
    header = Dev::Plan::Header.new(owner_repo: "d3mlabs/plans", number: 7, synced_at: "2026-01-01T00:00:00Z")

    When "rendering and re-splitting with a body"
    reparsed, body = Dev::Plan::Header.split(header.render + "# T\n")

    Then "the fields survive"
    reparsed.owner_repo == "d3mlabs/plans"
    reparsed.number == 7
    reparsed.synced_at == "2026-01-01T00:00:00Z"
    body == "# T\n"

    Cleanup
    nil
  end

  # The facts `dev plan pull` writes under `store:` (plans#137): every
  # kind of value the block carries — a timestamp, a title YAML would
  # otherwise read as a list, refs, a label list, a PR with its labels.
  def facts(pull_request: PlanPullRequests.pull_request(
    url: "https://github.com/d3mlabs/dev/pull/1300", head: "ai/1257-local-store", title: "A title: with a colon, a comma",
    mergeable: Dev::Plan::PullRequest::Mergeability::Unknown, checks: Dev::Plan::PullRequest::Checks::Pending,
    labels: [Dev::Plan::PullRequest::WORKFLOWS_PATCH_LABEL], patch_comment: "https://github.com/d3mlabs/dev/pull/1300#issuecomment-1",
  ))
    Dev::Plan::NodeFacts.new(
      read_at: "2026-12-29T03:20:14Z",
      title: "[held] `LocalStore` over pulled plan files: yes",
      closure: nil,
      labels: %w[held failed],
      assignees: ["jpduchesne"],
      blocked_by: [Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: 1258)],
      parent: Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 137),
      sub_issues: [Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: 1), Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/ai-flow", number: 2)],
      pull_request: pull_request,
      author: "JPDuchesne",
      updated_at: "2026-12-29T03:12:00Z",
    )
  end

  test "render writes the store's facts under `store:` after `synced_at:`, and split reads them back equal" do
    Given "a header carrying the facts pull read"
    header = Dev::Plan::Header.new(owner_repo: "d3mlabs/dev", number: 1257, synced_at: "2026-12-29T03:12:00Z", store: facts)

    When "rendering and re-splitting with a body"
    rendered = header.render
    reparsed, body = Dev::Plan::Header.split(rendered + "# T\n")

    Then "issue and synced_at keep their lines and their place; the block follows, indented, and reads back as the same facts"
    rendered.start_with?("<!-- ai-flow\nissue: d3mlabs/dev#1257\nsynced_at: 2026-12-29T03:12:00Z\nstore:\n  read_at: \"2026-12-29T03:20:14Z\"\n")
    rendered.include?("\n  state: open\n  state_reason: null\n  labels: [held, failed]\n  assignees: [jpduchesne]\n  parent: d3mlabs/plans#137\n")
    rendered.include?("\n  sub_issues: [d3mlabs/dev#1, d3mlabs/ai-flow#2]\n  pull_request:\n    url: https://github.com/d3mlabs/dev/pull/1300\n")
    rendered.include?("\n    state: open\n    merged: false\n    mergeable: unknown\n    checks: pending\n    labels: [workflows-patch]\n")
    rendered.end_with?("\n  author: JPDuchesne\n  updated_at: \"2026-12-29T03:12:00Z\"\n-->\n")
    reparsed.synced_at == "2026-12-29T03:12:00Z"
    reparsed.store == facts
    body == "# T\n"

    Cleanup
    nil
  end

  test "a closed node without a PR renders its closure and `pull_request: null`, and reads back" do
    Given
    closed = Dev::Plan::NodeFacts.new(
      read_at: "2026-12-29T03:20:14Z", title: "Done", closure: Dev::Plan::Closure::NotPlanned, labels: [], assignees: [],
      blocked_by: [], parent: nil, sub_issues: [], pull_request: nil, author: "", updated_at: nil,
    )
    header = Dev::Plan::Header.new(owner_repo: "d3mlabs/dev", number: 2, synced_at: "2026-01-01T00:00:00Z", store: closed)

    When
    rendered = header.render
    reparsed, _body = Dev::Plan::Header.split(rendered)

    Then
    rendered.include?("\n  state: closed\n  state_reason: not_planned\n  labels: []\n  assignees: []\n  parent: null\n  blocked_by: []\n  sub_issues: []\n  pull_request: null\n  author: \"\"\n  updated_at: null\n-->\n")
    reparsed.store == closed

    Cleanup
    nil
  end

  test "with_synced_at keeps the facts and with_store keeps the sync point" do
    Given
    header = Dev::Plan::Header.new(owner_repo: "d3mlabs/dev", number: 1257, synced_at: "2026-12-29T03:12:00Z", store: facts)
    refreshed = facts(pull_request: nil)

    Expect
    header.with_synced_at("2026-12-30T00:00:00Z").store == facts
    header.with_synced_at("2026-12-30T00:00:00Z").synced_at == "2026-12-30T00:00:00Z"
    header.with_store(refreshed).store == refreshed
    header.with_store(refreshed).synced_at == "2026-12-29T03:12:00Z"

    Cleanup
    nil
  end

  test "a header without the block reads as a header without facts, and renders without it" do
    Given
    content = "<!-- ai-flow\nissue: d3mlabs/dev#1\nsynced_at: 2026-07-13T17:41:02Z\n-->\n# T\n"

    When
    header, _body = Dev::Plan::Header.split(content)

    Then
    header.store.nil?
    header.render == "<!-- ai-flow\nissue: d3mlabs/dev#1\nsynced_at: 2026-07-13T17:41:02Z\n-->\n"

    Cleanup
    nil
  end

  test "a `store:` block that is not what dev wrote (#{label}) reads as no facts; the guard's two lines still read" do
    Given "the block hand-edited"
    content = "<!-- ai-flow\nissue: d3mlabs/dev#1\nsynced_at: 2026-07-13T17:41:02Z\nstore:\n#{block}-->\n# T\n"

    When
    header, body = Dev::Plan::Header.split(content)

    Then
    header.issue_ref == "d3mlabs/dev#1"
    header.synced_at == "2026-07-13T17:41:02Z"
    header.store.nil?
    body == "# T\n"

    Where
    label                      | block
    "broken yaml"              | "  labels: [held\n"
    "a key missing"            | "  read_at: \"2026-12-29T03:20:14Z\"\n  state: open\n"
    "a list as a word"         | "  read_at: \"x\"\n  title: t\n  state: open\n  state_reason: null\n  labels: held\n  assignees: []\n  parent: null\n  blocked_by: []\n  sub_issues: []\n  pull_request: null\n  author: a\n  updated_at: null\n"
    "a state dev never writes" | "  read_at: \"x\"\n  title: t\n  state: gone\n  state_reason: null\n  labels: []\n  assignees: []\n  parent: null\n  blocked_by: []\n  sub_issues: []\n  pull_request: null\n  author: a\n  updated_at: null\n"
    "not a mapping"            | "  - held\n"
  end

  test "issue body conversion round-trips a plan body" do
    Given "a plan body"
    plan_body = "# Title\n\ncontent\n"

    When "converting to an issue body and back"
    issue_body = Dev::Plan.to_issue_body(plan_body)
    round_tripped = Dev::Plan.from_issue_body(issue_body)

    Then "the body survives, normalized to a single trailing newline"
    issue_body == "# Title\n\ncontent\n"
    round_tripped == plan_body

    Cleanup
    nil
  end

  test "from_issue_body normalizes CRLF line endings from web edits" do
    Given "an issue body edited via the GitHub web UI"
    issue_body = "# Title\r\n\r\ncontent\r\n"

    Expect "LF-normalized plan body"
    Dev::Plan.from_issue_body(issue_body) == "# Title\n\ncontent\n"

    Cleanup
    nil
  end
end
