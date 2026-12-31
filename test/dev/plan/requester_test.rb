# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# Who a node's pass is for (dev#1298): the logins the PR names and asks
# for review, as a value over one or more logins.
transform!(RSpock::AST::Transformation)
class Dev::Plan::RequesterTest < Minitest::Test
  Requester = Dev::Plan::Requester
  DriverIdentity = Dev::Plan::DriverIdentity

  test "a requester names at least one login; an empty one is the typed refusal" do
    When
    Requester.new(logins: [])

    Then
    raises Requester::EmptyError
  end

  test "the logins keep the store's order and appear once" do
    Expect
    Requester.new(logins: ["pat", "JPDuchesne", "pat"]).logins == ["pat", "JPDuchesne"]
  end

  test "the input form joins the logins by a comma and parse reads it back, blanks tolerated (#{text.inspect})" do
    Expect
    Requester.parse(text) == Requester.new(logins: logins)
    Requester.new(logins: logins).to_s == logins.join(",")

    Where
    text                  | logins
    "JPDuchesne"          | ["JPDuchesne"]
    "JPDuchesne,pat"      | ["JPDuchesne", "pat"]
    " JPDuchesne , pat ," | ["JPDuchesne", "pat"]
  end

  test "parse refuses an input naming nobody (#{text.inspect})" do
    When
    Requester.parse(text)

    Then
    raises Requester::EmptyError

    Where
    text | _
    ""   | nil
    " ," | nil
  end

  test "the PR body mentions every login; a mark backticks each, so nobody is pinged" do
    Given
    requester = Requester.new(logins: ["JPDuchesne", "pat"])

    Expect
    requester.mention == "@JPDuchesne, @pat"
    requester.backticked == "`@JPDuchesne`, `@pat`"
  end

  test "the reviewers are the humans: the build user and any bot login are never asked (#{logins.inspect})" do
    Expect
    Requester.new(logins: logins).reviewers == reviewers

    Where
    logins                                       | reviewers
    ["JPDuchesne", "pat"]                        | ["JPDuchesne", "pat"]
    ["d3mlabs-buildhost"]                        | []
    ["ai-flow-d3m[bot]"]                         | []
    ["JPDuchesne", "d3mlabs-buildhost", "x[bot]"] | ["JPDuchesne"]
  end

  test "humans are an issue's assignees less its driver and any machine login (#{assignees.inspect}, driver #{driver.inspect})" do
    Expect
    Requester.humans(assignees, driver: driver && DriverIdentity.new(login: driver)) == humans

    Where
    assignees                                   | driver              | humans
    []                                          | nil                 | []
    ["JPDuchesne"]                              | nil                 | ["JPDuchesne"]
    ["JPDuchesne"]                              | "JPDuchesne"        | []
    ["JPDuchesne", "pat"]                       | "JPDuchesne"        | ["pat"]
    ["JPDuchesne", "d3mlabs-buildhost"]         | "d3mlabs-buildhost" | ["JPDuchesne"]
    ["d3mlabs-buildhost", "ai-flow-d3m[bot]"]   | nil                 | []
  end

  test "a requester is a value over its logins" do
    Expect
    assert_value_semantics Requester.new(logins: ["JPDuchesne", "pat"]),
      equal_to: Requester.new(logins: ["JPDuchesne", "pat"]),
      unequal_to: [Requester.new(logins: ["pat", "JPDuchesne"]), Requester.new(logins: ["JPDuchesne"]), "JPDuchesne,pat"]
  end
end
