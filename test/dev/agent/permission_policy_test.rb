# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/agent/cli_error"
require "dev/agent/permission_policy"

transform!(RSpock::AST::Transformation)
class Dev::Agent::PermissionPolicyTest < Minitest::Test
  test "without --force only read-only tool kinds are allowed; --force allows every request" do
    When
    decision = Dev::Agent::PermissionPolicy.new(force: force).decide({ "toolCall" => { "kind" => kind, "title" => "t" } })

    Then
    decision.allowed == allowed
    decision.outcome == (allowed ? :allow : :reject)
    decision.word == (allowed ? "allow" : "reject")
    decision.kind == kind
    decision.title == "t"

    Where
    force | kind      | allowed
    false | "read"    | true
    false | "search"  | true
    false | "fetch"   | true
    false | "think"   | true
    false | "edit"    | false
    false | "execute" | false
    false | "delete"  | false
    false | ""        | false
    true  | "edit"    | true
    true  | "execute" | true
    true  | ""        | true
  end

  test "a request without a toolCall is a request of no kind: rejected unless forced" do
    Expect
    Dev::Agent::PermissionPolicy.new(force: false).decide({}).allowed == false
    Dev::Agent::PermissionPolicy.new(force: true).decide({}).allowed == true
  end

  # The CLI's own error line, which a turn may end on.
  test "CliError.ending reads the CLI's error line a turn's text ends on, and only that shape, and knows the retriable one" do
    When
    error = Dev::Agent::CliError.ending(text)

    Then
    [error&.name, error&.retriable?] == [name, retriable]
    error.nil? || error.to_s == text.strip.lines.last.strip

    Where
    text                                                    | name              | retriable
    "hello\nError: RetriableError: stream closed"           | "RetriableError"  | true
    "Error: RetriableError: x\n"                            | "RetriableError"  | true
    "done\nError: AuthError: bad key"                       | "AuthError"       | false
    "Error: RetriableError: early\nthen fine"               | nil               | nil
    "all good"                                              | nil               | nil
    "error: lowercase: no"                                  | nil               | nil
    ""                                                      | nil               | nil
  end
end
