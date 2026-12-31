# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/fake_plan_issues"
require "support/plan_pull_requests"

# The writer of a PR's rework count (dev#1338): one comment posted at the
# first pass, edited at each after, marked spent once, reset by resume.
transform!(RSpock::AST::Transformation)
class Dev::Plan::ReworkLedgerTest < Minitest::Test
  Ledger = Dev::Plan::ReworkLedger
  Count = Dev::Plan::ReworkCount
  PullRequest = Dev::Plan::PullRequest

  URL = "https://github.com/d3mlabs/dev/pull/30"

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/dev")
  end

  # dev#30's PR, red by default, carrying the count read from the issues.
  def pull_request(rework: nil, mergeable: PullRequest::Mergeability::Mergeable, checks: PullRequest::Checks::Failure)
    PlanPullRequests.pull_request(url: URL, head: "ai/30-x", mergeable: mergeable, checks: checks, rework: rework)
  end

  # The count comment as a previous pass left it, seeded and read back.
  def seeded(issues, passes:, spent: false)
    issues.seed_comment(ref("dev#30"), "#{Count.marker(passes: passes, spent: spent)}\n🔁 rework")
    Count.find(issues.comments(ref("dev#30")))
  end

  test "the first pass posts the count comment on the PR, naming the pass, the cap, the PR's standing and the way back" do
    Given
    issues = FakePlanIssues.new
    ledger = Ledger.new(issues: issues)

    When
    count = ledger.count(pull_request, node: ref("dev#30"), cap: 3)

    Then
    count == Count.new(passes: 1, spent: false, comment_id: 1, comment_url: "https://github.com/d3mlabs/dev/issues/30#issuecomment-1")
    issues.writes == [[
      :comment, "d3mlabs/dev#30",
      "<!-- dev:rework passes:1 -->\n" \
        "🔁 rework 1 of 3 — `dev plan build-node --rework` on this ❌ red PR (checks failed).\n" \
        "`dev plan resume d3mlabs/dev#30` resets the count.",
    ]]
    Count.find(issues.comments(ref("dev#30"))) == count
  end

  test "a later pass edits the count comment in place, the PR 💥 conflicting and ❌ red at once" do
    Given
    issues = FakePlanIssues.new
    ledger = Ledger.new(issues: issues)
    before = seeded(issues, passes: 1)

    When
    count = ledger.count(pull_request(rework: before, mergeable: PullRequest::Mergeability::Conflicting), node: ref("dev#30"), cap: 3)

    Then
    count == Count.new(passes: 2, spent: false, comment_id: before.comment_id, comment_url: before.comment_url)
    issues.writes == [[
      :edit_comment, "d3mlabs/dev#30", before.comment_id,
      "<!-- dev:rework passes:2 -->\n" \
        "🔁 rework 2 of 3 — `dev plan build-node --rework` on this 💥 conflicting PR (conflicting and checks failed).\n" \
        "`dev plan resume d3mlabs/dev#30` resets the count.",
    ]]
    Count.find(issues.comments(ref("dev#30"))) == count
  end

  test "the cap spent edits the comment to name the last failure and the ways out, its marker saying spent" do
    Given
    issues = FakePlanIssues.new
    ledger = Ledger.new(issues: issues)
    before = seeded(issues, passes: 3)

    When
    ledger.spend(pull_request(rework: before), node: ref("dev#30"), cap: 3)

    Then
    issues.writes == [[
      :edit_comment, "d3mlabs/dev#30", before.comment_id,
      "<!-- dev:rework passes:3 spent -->\n" \
        "🔁 rework cap spent — 3 of 3 passes, the PR still ❌ red (checks failed).\n" \
        "The driver starts no pass on it: `dev plan resume d3mlabs/dev#30` resets the count, `dev plan rework d3mlabs/dev#30` asks one more pass.",
    ]]
    Count.find(issues.comments(ref("dev#30"))) == Count.new(passes: 3, spent: true, comment_id: before.comment_id, comment_url: before.comment_url)
  end

  test "spending a cap over a PR with no count is a dev bug, named" do
    Given
    ledger = Ledger.new(issues: FakePlanIssues.new)

    When
    error = assert_raises(Ledger::NoCountError) { ledger.spend(pull_request, node: ref("dev#30"), cap: 3) }

    Then
    error.message == "#{URL} carries no rework count to mark spent"
  end

  test "reset puts the count back to none when one #{label}: written #{written}" do
    Given
    issues = FakePlanIssues.new
    ledger = Ledger.new(issues: issues)
    before = seeded(issues, passes: passes, spent: spent) unless passes.nil?

    When
    reset = ledger.reset(pull_request, node: ref("dev#30"))

    Then
    reset == written
    issues.writes.size == (written ? 1 : 0)
    !written || issues.writes.first == [
      :edit_comment, "d3mlabs/dev#30", before.comment_id,
      "<!-- dev:rework passes:0 -->\n🔁 rework count reset by `dev plan resume d3mlabs/dev#30` — the driver's passes on this PR start over.",
    ]
    !written || Count.find(issues.comments(ref("dev#30"))) == Count.new(passes: 0, spent: false, comment_id: before.comment_id, comment_url: before.comment_url)

    Where
    label                       | passes | spent | written
    "stands at two passes"      | 2      | false | true
    "stands spent"              | 3      | true  | true
    "was spent at no passes"    | 0      | true  | true
    "stands already at none"    | 0      | false | false
    "was never written"         | nil    | false | false
  end

  test "a count comment gone from under the ledger is a failed write, never a silent no-op" do
    Given
    issues = FakePlanIssues.new
    ledger = Ledger.new(issues: issues)
    gone = Count.new(passes: 1, spent: false, comment_id: 99, comment_url: "#{URL}#issuecomment-99")

    Expect
    assert_raises(Dev::Plan::Issues::Error) { ledger.count(pull_request(rework: gone), node: ref("dev#30"), cap: 3) }.message.include?("comments/99")
    assert_raises(Dev::Plan::Issues::Error) { ledger.spend(pull_request(rework: gone), node: ref("dev#30"), cap: 3) }.message.include?("comments/99")
  end
end
