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
    "plans#176"                                 | "d3mlabs/plans#176"
    "ai-flow#253"                               | "d3mlabs/ai-flow#253"
    "JPDuchesne/snappy#176"                     | "JPDuchesne/snappy#176"
    "https://github.com/JPDuchesne/snappy/issues/176" | "JPDuchesne/snappy#176"
    "https://github.com/JPDuchesne/snappy/issues/176#issuecomment-1" | "JPDuchesne/snappy#176"
  end

  test "parse resolves repo#n under default_org #{default_org.inspect} from JPDuchesne/snappy as #{expected}: the org when set, the target's owner otherwise" do
    Expect
    Dev::Plan::IssueRef.parse("plans#104", default_repo: "JPDuchesne/snappy", default_org:).to_s == expected

    Where
    default_org | expected
    "d3mlabs"   | "d3mlabs/plans#104"
    nil         | "JPDuchesne/plans#104"
  end

  test "parse leaves a bare number in the target repo and a qualified ref as written whatever default_org says" do
    Expect
    Dev::Plan::IssueRef.parse(text, default_repo: "JPDuchesne/snappy", default_org: "d3mlabs").to_s == expected

    Where
    text                     | expected
    "176"                    | "JPDuchesne/snappy#176"
    "acme/tool#3"            | "acme/tool#3"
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
    "d3mlabs#"
    "#"
    "https://github.com/d3mlabs/demo/pull/1"
    "a/b/c#1"
  end

  test "url is the issue's page" do
    Expect
    Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 5).url == "https://github.com/d3mlabs/demo/issues/5"
  end

  test "relative_to shortens #{ref} to #{expected} when read from #{from}: same owner drops it, another keeps the full form" do
    Expect
    Dev::Plan::IssueRef.parse(ref, default_repo: "d3mlabs/demo").relative_to(from) == expected

    Where
    ref                       | from             | expected
    "d3mlabs/plans#104"       | "d3mlabs/dev"    | "plans#104"
    "d3mlabs/dev#1072"        | "d3mlabs/dev"    | "dev#1072"
    "JPDuchesne/snappy#176"   | "d3mlabs/dev"    | "JPDuchesne/snappy#176"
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
