# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# The identity a relay drives as (plans#139; dev#1293): `plan.driver` when
# declared, the token's login otherwise, and a refusal naming the setting
# when the token has no login a plan can be assigned to.
transform!(RSpock::AST::Transformation)
class Dev::Plan::DriverIdentityTest < Minitest::Test
  include ValueSemanticsAssertions

  # What `gh api user` says under an App installation token — a sample the
  # port's adapter raised, not a string dev wrote into it.
  APP_TOKEN_REFUSAL = "gh api user failed: gh: Resource not accessible by integration (HTTP 403)"

  test "a declared `plan.driver` is the identity, and the token is not asked" do
    Given
    asked = false

    When
    identity = Dev::Plan::DriverIdentity.resolve(declared: "d3mlabs-buildhost") do
      asked = true
      "JPDuchesne"
    end

    Then
    identity == Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost")
    identity.login == "d3mlabs-buildhost"
    identity.to_s == "d3mlabs-buildhost"
    !asked
  end

  test "unset under a user token, the token's login is the identity — a laptop drives as the login it already writes as" do
    Expect
    Dev::Plan::DriverIdentity.resolve(declared: nil) { "JPDuchesne" } == Dev::Plan::DriverIdentity.new(login: "JPDuchesne")
  end

  test "unset under an App installation token, whose `gh api user` has no user to answer with, is refused naming `plan.driver` and the token's answer" do
    When
    error = assert_raises(Dev::Plan::DriverIdentity::NotAssignableError) do
      Dev::Plan::DriverIdentity.resolve(declared: nil) { raise Dev::Plan::Issues::Error, APP_TOKEN_REFUSAL }
    end

    Then
    error.message == "plan.driver is unset and the token has no user login to drive as (#{APP_TOKEN_REFUSAL}) — " \
      "an App installation's token cannot be a plan's assignee; set plan.driver (DEV_PLAN_DRIVER, the user file, or the system file the deployment installs)."
  end

  test "unset under a bot's token (`#{login}`) is refused naming `plan.driver`: GitHub assigns no bot" do
    When
    error = assert_raises(Dev::Plan::DriverIdentity::NotAssignableError) { Dev::Plan::DriverIdentity.resolve(declared: nil) { login } }

    Then
    error.message == "`#{login}` is a bot's login and cannot be a plan's assignee, so nothing can drive as it — " \
      "set plan.driver (DEV_PLAN_DRIVER, the user file, or the system file the deployment installs) to the user the relay drives as."

    Where
    login                  | _
    "github-actions[bot]"  | nil
    "ai-flow-d3m[bot]"     | nil
  end

  test "a declared bot's login is refused the same way: the setting names who a relay drives as, and that is never a bot" do
    When
    Dev::Plan::DriverIdentity.resolve(declared: "ai-flow-d3m[bot]") { "JPDuchesne" }

    Then
    raises Dev::Plan::DriverIdentity::NotAssignableError
  end

  test "an error the token's read raises that is not the port's passes through untouched" do
    When
    Dev::Plan::DriverIdentity.resolve(declared: nil) { raise IOError, "closed stream" }

    Then
    raises IOError
  end

  test "the identity is a value over its login" do
    Expect
    assert_value_semantics Dev::Plan::DriverIdentity.new(login: "JPDuchesne"),
      equal_to: Dev::Plan::DriverIdentity.new(login: "JPDuchesne"),
      unequal_to: [Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost"), "JPDuchesne"]
  end

  # plans#139, *the driver is the assignee* (dev#1295): the build user
  # among an issue's assignees drives it, whoever owns it beside; else
  # the first assignee; an unassigned issue has no driver.
  test "among #{assignees.inspect} the driver is #{login.inspect}" do
    Expect
    Dev::Plan::DriverIdentity.among(assignees) == (login && Dev::Plan::DriverIdentity.new(login: login))

    Where
    assignees                                | login
    []                                       | nil
    ["JPDuchesne"]                           | "JPDuchesne"
    ["JPDuchesne", "alice"]                  | "JPDuchesne"
    ["JPDuchesne", "d3mlabs-buildhost"]      | "d3mlabs-buildhost"
    ["d3mlabs-buildhost", "JPDuchesne"]      | "d3mlabs-buildhost"
    [Dev::Plan::DriverIdentity::BUILD_USER_LOGIN] | "d3mlabs-buildhost"
  end

  test "an assignee that is a bot's login — a store block written by hand — is refused as not assignable" do
    When
    Dev::Plan::DriverIdentity.among(["ai-flow-d3m[bot]"])

    Then
    raises Dev::Plan::DriverIdentity::NotAssignableError
  end

  # dev#1298: a machine login — the build user, any `[bot]` — is never a
  # requester's human and never asked for review.
  test "#{login.inspect} is #{machine ? "a machine's" : "a human's"} login" do
    Expect
    Dev::Plan::DriverIdentity.machine?(login) == machine

    Where
    login                                         | machine
    "JPDuchesne"                                  | false
    "d3mlabs-buildhost"                           | true
    Dev::Plan::DriverIdentity::BUILD_USER_LOGIN   | true
    "ai-flow-d3m[bot]"                            | true
    "github-actions[bot]"                         | true
    "bot"                                         | false
  end
end
