# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/fake_plan_issues"

# A Plan::Issues stand-in answering permission lookups from a table and
# counting them; a login absent from the table is a lookup the forge refuses.
class FakePermissionIssues < FakePlanIssues
  attr_reader :lookups

  def initialize(permissions)
    super()
    @permissions = permissions
    @lookups = []
  end

  def collaborator_permission(owner_repo, login)
    @lookups << [owner_repo, login]
    @permissions.fetch([owner_repo, login]) { raise Dev::Plan::Issues::Error, "HTTP 404" }
  end
end

transform!(RSpock::AST::Transformation)
class Dev::Plan::ProvenanceTest < Minitest::Test
  test "a login holding #{permission.inspect} on the repo is trusted: #{trusted}" do
    Given
    issues = FakePermissionIssues.new({ ["d3mlabs/dev", "login"] => permission })

    Expect
    Dev::Plan::Provenance.new(issues: issues).trusted?("login", owner_repo: "d3mlabs/dev") == trusted

    Where
    permission | trusted
    "admin"    | true
    "write"    | true
    "read"     | false
    "none"     | false
  end

  test "the gate fails closed: the ghost author never asks, a failed lookup reads as untrusted" do
    Given
    issues = FakePermissionIssues.new({})
    provenance = Dev::Plan::Provenance.new(issues: issues)

    Expect
    !provenance.trusted?("", owner_repo: "d3mlabs/dev")
    !provenance.trusted?("stranger", owner_repo: "d3mlabs/dev")
    issues.lookups == [["d3mlabs/dev", "stranger"]]
  end

  test "a verdict is memoized per login and repo: the same pair asks once, another repo asks again" do
    Given
    issues = FakePermissionIssues.new({ ["d3mlabs/dev", "login"] => "write", ["d3mlabs/plans", "login"] => "read" })
    provenance = Dev::Plan::Provenance.new(issues: issues)

    When
    verdicts = [
      provenance.trusted?("login", owner_repo: "d3mlabs/dev"),
      provenance.trusted?("login", owner_repo: "d3mlabs/dev"),
      provenance.trusted?("login", owner_repo: "d3mlabs/plans"),
    ]

    Then
    verdicts == [true, true, false]
    issues.lookups == [["d3mlabs/dev", "login"], ["d3mlabs/plans", "login"]]
  end
end
