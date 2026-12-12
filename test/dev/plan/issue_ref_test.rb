# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::IssueRefTest < Minitest::Test
  test "parse reads #{text.inspect} as #{expected} against the default repo d3mlabs/demo" do
    Expect
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/demo").to_s == expected

    Where
    text                                        | expected
    "176"                                       | "d3mlabs/demo#176"
    "#176"                                      | "d3mlabs/demo#176"
    "JPDuchesne/snappy#176"                     | "JPDuchesne/snappy#176"
    "https://github.com/JPDuchesne/snappy/issues/176" | "JPDuchesne/snappy#176"
    "https://github.com/JPDuchesne/snappy/issues/176#issuecomment-1" | "JPDuchesne/snappy#176"
  end

  test "parse refuses #{text.inspect} with the typed error naming the forms it takes" do
    Expect
    error = assert_raises(Dev::Plan::IssueRef::MalformedError) do
      Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/demo")
    end
    error.message.include?(text)
    error.message.include?("owner/repo#n")

    Where
    text
    ""
    "abc"
    "d3mlabs/demo"
    "d3mlabs#1"
    "https://github.com/d3mlabs/demo/pull/1"
    "a/b/c#1"
  end

  test "two refs to the same issue are equal and hash alike; to_s is the owner/repo#n form" do
    Given
    a = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 7)
    b = Dev::Plan::IssueRef.parse("7", default_repo: "d3mlabs/demo")

    Expect
    a == b
    a.hash == b.hash
    a.to_s == "d3mlabs/demo#7"
    a.owner_repo == "d3mlabs/demo"
    a.number == 7

    Cleanup
    nil
  end
end
