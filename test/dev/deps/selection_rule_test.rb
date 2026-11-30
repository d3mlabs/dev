# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/selection_rule"
require "dev/deps/series_head"
require "dev/deps/package_version"
require "dev/deps/requirement"
require "dev/deps/tag_scheme"
require "dev/lifecycle/series"

transform!(RSpock::AST::Transformation)
class Dev::Deps::SelectionRuleTest < Minitest::Test
  Head = Dev::Deps::SelectionRule::Head
  Greatest = Dev::Deps::SelectionRule::Greatest

  def head(major, version)
    Dev::Deps::SeriesHead.new(series: Dev::Lifecycle::Series.new(major), version:)
  end

  def version(string)
    Dev::Deps::PackageVersion.new(version: string, source: string)
  end

  # The tags a requirement admits out of a universe, as the Resolver hands them over.
  def candidates(requirement, universe)
    parsed = Dev::Deps::Requirement.parse(requirement)
    universe.map { |v| version(v) }.select { |v| Dev::Deps::TagScheme.new.satisfies?(v, parsed) }
  end

  def rule_for(requirement, heads:, universe: %w[1.3.0 1.4.0 2.0.0], scheme: Dev::Deps::TagScheme.new)
    Dev::Deps::SelectionRule.choose(requirement: Dev::Deps::Requirement.parse(requirement), scheme:, heads:, candidates: candidates(requirement, universe))
  end

  test "#{requirement.inspect} on a universe with heads resolves among the deployed releases: #{picked}" do
    Given "tags 1.3.0, 1.4.0, 2.0.0 with v1 rolled back to 1.3.0 and v2 at 2.0.0"
    heads = [head(1, "1.3.0"), head(2, "2.0.0")]

    When
    choice = rule_for(requirement, heads:)

    Then "a release past its series' head is passed over whatever the range's spelling; the pick is a head when the greatest admitted is one"
    choice.version.version == picked
    choice.rule == Head.new(head: head(head_major, picked), passed_over: passed)
    choice.rule.explanation == said

    Where
    requirement   | head_major | picked  | passed    | said
    "^1"          | 1          | "1.3.0" | ["1.4.0"] | "series head v1 → 1.3.0; 1.4.0 cut, not deployed"
    ">= 1, < 2"   | 1          | "1.3.0" | ["1.4.0"] | "series head v1 → 1.3.0; 1.4.0 cut, not deployed"
    ">= 1"        | 2          | "2.0.0" | ["1.4.0"] | "series head v2 → 2.0.0; 1.4.0 cut, not deployed"
    "^1.2"        | 1          | "1.3.0" | ["1.4.0"] | "series head v1 → 1.3.0; 1.4.0 cut, not deployed"
    ">= 1.2, < 2" | 1          | "1.3.0" | ["1.4.0"] | "series head v1 → 1.3.0; 1.4.0 cut, not deployed"
    "<= 1.3.0"    | 1          | "1.3.0" | []        | "series head v1 → 1.3.0"
  end

  test "an exact ask names a release and is never gated: #{requirement.inspect} → #{picked}" do
    Given "v1 rolled back to 1.3.0 while 1.4.0 is cut"
    heads = [head(1, "1.3.0")]

    When
    choice = rule_for(requirement, heads:)

    Then "the author chose; the rule is the greatest of the one candidate, beside the heads"
    choice.version.version == picked
    choice.rule == Greatest.new(beside: heads, passed_over: [])
    choice.rule.explanation == "greatest satisfying"

    Where
    requirement | picked
    "1.4.0"     | "1.4.0"
    "= 1.4.0"   | "1.4.0"
  end

  test "a range nothing deployed satisfies is refused, naming the release passed over, the head, and the one spelling that names it" do
    Given "v1 at 1.3.0 while 1.4.0 is cut; v2 at 2.0.0 while 2.1.0 is cut; 3.0.0 cut with no v3"
    heads = [head(1, "1.3.0"), head(2, "2.0.0")]

    When
    rule_for(requirement, heads:, universe: %w[1.3.0 1.4.0 2.0.0 2.1.0 3.0.0])

    Then
    error = raises Dev::Deps::SelectionRule::NothingDeployedError
    error.message == message

    Where
    requirement   | message
    ">= 1.4, < 2" | "1.4.0 is cut past v1 → 1.3.0 — a range resolves among deployed releases; name it (tag: \"1.4.0\") or wait for its deploy"
    ">= 2.1"      | "2.1.0 is cut past v2 → 2.0.0, 3.0.0 is cut and v3 keeps no pointer — a range resolves among deployed releases; name it (tag: \"3.0.0\") or wait for its deploy"
    "^3"          | "3.0.0 is cut and v3 keeps no pointer — a range resolves among deployed releases; name it (tag: \"3.0.0\") or wait for its deploy"
  end

  test "a series head at a pre-release is the series' deployed state: the releases after it are not admitted" do
    Given "v1 pointing at 1.0.0-rc.1, ^1 admitting 1.0.0 and 1.1.0 but not the rc"
    heads = [head(1, "1.0.0-rc.1")]

    When
    rule_for("^1", heads:, universe: %w[1.0.0-rc.1 1.0.0 1.1.0])

    Then
    error = raises Dev::Deps::SelectionRule::NothingDeployedError
    error.message.start_with?("1.0.0, 1.1.0 are cut past v1 → 1.0.0-rc.1")
  end

  test "below a head the greatest admitted wins, beside the heads it did not reach" do
    Given "v1 at 1.3.0; the ask stops short of it"
    heads = [head(1, "1.3.0")]

    When
    choice = rule_for("< 1.3.0", heads:, universe: %w[1.1.0 1.2.0 1.3.0 1.4.0])

    Then
    choice.rule == Greatest.new(beside: heads, passed_over: [])
    choice.version.version == "1.2.0"
    choice.rule.explanation == "greatest satisfying"
  end

  test "a head whose version is not a candidate does not name the pick: the greatest admitted does" do
    Given "v1 at 1.3.0, which the declaration's platform rules out of the candidates"
    heads = [head(1, "1.3.0")]

    When
    choice = Dev::Deps::SelectionRule.choose(requirement: Dev::Deps::Requirement.parse("^1"), scheme: Dev::Deps::TagScheme.new, heads:, candidates: [version("1.2.0"), version("1.4.0")])

    Then
    choice.rule == Greatest.new(beside: heads, passed_over: ["1.4.0"])
    choice.version.version == "1.2.0"
    choice.rule.explanation == "greatest satisfying; 1.4.0 cut, not deployed"
  end

  test "a universe with no heads admits everything: the greatest satisfying, with nothing to say" do
    When
    choice = rule_for(">= 1", heads: [])

    Then
    choice.rule == Greatest.new(beside: [], passed_over: [])
    choice.version.version == "2.0.0"
    choice.rule.explanation.nil?
  end

  test "a tag that is no version belongs to no series and is never gated" do
    Given "an exact ask for a non-version tag on a repo that keeps heads"
    heads = [head(1, "1.3.0")]

    When
    choice = Dev::Deps::SelectionRule.choose(requirement: Dev::Deps::Requirement::Exact.new(version: "toolchain-2"), scheme: Dev::Deps::TagScheme.new, heads:, candidates: [version("toolchain-2")])

    Then
    choice.version.version == "toolchain-2"
    choice.rule == Greatest.new(beside: heads, passed_over: [])
  end

  test "a scheme-less channel resolves by the last listed, as the Resolver always read a scheme-less universe" do
    Given "versions in the order the universe listed them"
    candidates = [version("b"), version("a")]

    When "no scheme orders them"
    choice = Dev::Deps::SelectionRule.choose(requirement: Dev::Deps::Requirement.parse(""), scheme: nil, heads: [], candidates:)

    Then
    choice.rule == Greatest.new(beside: [], passed_over: [])
    choice.version.version == "a"
    choice.rule.explanation.nil?
  end

  test "rules compare by the rule and its facts" do
    Expect
    assert_value_semantics Head.new(head: head(1, "1.3.0"), passed_over: []),
      equal_to: Head.new(head: head(1, "1.3.0"), passed_over: []),
      unequal_to: [Head.new(head: head(1, "1.4.0"), passed_over: []), Head.new(head: head(1, "1.3.0"), passed_over: ["1.4.0"]), Greatest.new(beside: [], passed_over: [])]
    assert_value_semantics Greatest.new(beside: [head(1, "1.3.0")], passed_over: []),
      equal_to: Greatest.new(beside: [head(1, "1.3.0")], passed_over: []),
      unequal_to: [Greatest.new(beside: [], passed_over: []), Greatest.new(beside: [head(1, "1.3.0")], passed_over: ["1.4.0"])]
  end

  test "a series head names the pointer and what it points at" do
    Expect
    head(1, "v1.3.0").to_s == "v1 → v1.3.0"
    assert_value_semantics head(1, "v1.3.0"), equal_to: head(1, "v1.3.0"), unequal_to: [head(2, "v1.3.0"), head(1, "v1.4.0")]
  end
end
