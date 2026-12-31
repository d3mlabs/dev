# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/plan_pull_requests"

# The rule behind the `rework` derivation (dev#1338): the cap `plan:
# rework:` names, the driver's identity, and the verdict on one 💥/❌ PR.
transform!(RSpock::AST::Transformation)
class Dev::Plan::ReworkRuleTest < Minitest::Test
  Rule = Dev::Plan::ReworkRule
  Outcome = Rule::Outcome
  HeadCommit = Dev::Plan::HeadCommit
  PullRequest = Dev::Plan::PullRequest

  URL = "https://github.com/d3mlabs/dev/pull/30"
  RULE = Rule.new(cap: 3, identity: "JPDuchesne")

  class << self
    # dev#30's PR, red by default, with the head commit and count the store read.
    def pull_request(head_commit:, passes: nil, mergeable: PullRequest::Mergeability::Mergeable, checks: PullRequest::Checks::Failure)
      PlanPullRequests.pull_request(
        url: URL, head: "ai/30-x", mergeable: mergeable, checks: checks, head_commit: head_commit,
        rework: passes && PlanPullRequests.rework_count(url: URL, passes: passes),
      )
    end
  end

  OWN_PASS = HeadCommit.new(author: "jpduchesne", pass: true)
  RED = PullRequest::Standing::Red
  CONFLICTING = PullRequest::Standing::Conflicting

  test "the cap is a count of passes, one or more; the default is three" do
    Expect
    Rule::DEFAULT_CAP == 3
    Rule.new(cap: 1, identity: "x").cap == 1
    assert_raises(Rule::InvalidCapError) { Rule.new(cap: 0, identity: "x") }.message == "`plan: rework:` is a count of passes, one or more, not 0"
    assert_raises(Rule::InvalidCapError) { Rule.new(cap: -2, identity: "x") }.message.end_with?("not -2")
  end

  test "the verdict on a PR #{label}: #{outcome.serialize}, `#{reason}`" do
    When
    verdict = RULE.verdict(pull_request)

    Then
    verdict == Rule::Verdict.new(outcome: outcome, passes: passes, cap: 3, standing: standing, author: author)
    verdict.reason == reason
    verdict.due? == (outcome == Outcome::Due)
    verdict.spent? == (outcome == Outcome::Spent)
    verdict.to_h == { "outcome" => outcome.serialize, "passes" => passes, "cap" => 3, "author" => author }

    Where
    label                                                   | pull_request                                                                                       | outcome        | passes | standing    | author       | reason
    "red with no count, the driver's own pass at head"      | pull_request(head_commit: OWN_PASS)                                                                | Outcome::Due   | 0      | RED         | nil          | "rework 1 of 3 — PR ❌ red"
    "conflicting at two passes, the driver's pass at head"  | pull_request(head_commit: OWN_PASS, passes: 2, mergeable: PullRequest::Mergeability::Conflicting)  | Outcome::Due   | 2      | CONFLICTING | nil          | "rework 3 of 3 — PR 💥 conflicting"
    "red, its head commit not read"                         | pull_request(head_commit: nil, passes: 1)                                                          | Outcome::Due   | 1      | RED         | nil          | "rework 2 of 3 — PR ❌ red"
    "red at the cap"                                        | pull_request(head_commit: OWN_PASS, passes: 3)                                                     | Outcome::Spent | 3      | RED         | nil          | "rework cap spent — 3 of 3, PR still ❌ red"
    "conflicting past the cap, a hand's request counted"    | pull_request(head_commit: OWN_PASS, passes: 4, mergeable: PullRequest::Mergeability::Conflicting)  | Outcome::Spent | 4      | CONFLICTING | nil          | "rework cap spent — 4 of 3, PR still 💥 conflicting"
    "red with a hand's commit at head"                      | pull_request(head_commit: HeadCommit.new(author: "pathand", pass: false))                          | Outcome::Taken | 0      | RED         | "pathand"    | "taken by `pathand`"
    "red with the requester's own hand at head"             | pull_request(head_commit: HeadCommit.new(author: "JPDuchesne", pass: false), passes: 1)            | Outcome::Taken | 1      | RED         | "JPDuchesne" | "taken by `JPDuchesne`"
    "red with another driver's pass at head"                | pull_request(head_commit: HeadCommit.new(author: "other", pass: true), passes: 3)                  | Outcome::Taken | 3      | RED         | "other"      | "taken by `other`"
  end

  test "to_h and from_h round-trip; a rule is a value, and from_h refuses a cap under one" do
    Expect
    RULE.to_h == { "cap" => 3, "identity" => "JPDuchesne" }
    Rule.from_h(RULE.to_h) == RULE
    Rule.from_h({ "cap" => "2", "identity" => "x" }) == Rule.new(cap: 2, identity: "x")
    assert_value_semantics(RULE, equal_to: Rule.new(cap: 3, identity: "JPDuchesne"), unequal_to: [Rule.new(cap: 2, identity: "JPDuchesne"), Rule.new(cap: 3, identity: "other")])
    assert_raises(Rule::InvalidCapError) { Rule.from_h({ "cap" => 0, "identity" => "x" }) }.is_a?(ArgumentError)
    assert_raises(KeyError) { Rule.from_h({ "cap" => 3 }) }.is_a?(KeyError)
  end

  test "a verdict is a value over its outcome, count, cap, standing and author" do
    Given
    verdict = Rule::Verdict.new(outcome: Outcome::Taken, passes: 1, cap: 3, standing: RED, author: "pathand")

    Expect
    assert_value_semantics(
      verdict,
      equal_to: Rule::Verdict.new(outcome: Outcome::Taken, passes: 1, cap: 3, standing: RED, author: "pathand"),
      unequal_to: [
        Rule::Verdict.new(outcome: Outcome::Due, passes: 1, cap: 3, standing: RED, author: "pathand"),
        Rule::Verdict.new(outcome: Outcome::Taken, passes: 2, cap: 3, standing: RED, author: "pathand"),
        Rule::Verdict.new(outcome: Outcome::Taken, passes: 1, cap: 3, standing: CONFLICTING, author: "pathand"),
        Rule::Verdict.new(outcome: Outcome::Taken, passes: 1, cap: 3, standing: RED, author: "other"),
      ],
    )
  end
end
