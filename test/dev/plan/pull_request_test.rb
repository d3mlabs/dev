# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/plan_pull_requests"

# A node's PR and what it waits on (dev#1180): the mergeability and
# checks GitHub read make its standing — the glyph of its row — and
# whether a dependent may stack on it.
transform!(RSpock::AST::Transformation)
class Dev::Plan::PullRequestTest < Minitest::Test
  PullRequest = Dev::Plan::PullRequest
  URL = "https://github.com/d3mlabs/dev/pull/30"

  def pull_request(mergeable, checks)
    PlanPullRequests.pull_request(url: URL, head: "ai/10-base", title: "Base", mergeable: mergeable, checks: checks)
  end

  test "#{mergeable.serialize} and checks #{checks.serialize} stand #{standing.serialize} (#{glyph}), #{base ? "a base" : "no base"}" do
    Given
    pr = pull_request(mergeable, checks)

    Expect
    pr.standing == standing
    pr.standing.glyph == glyph
    pr.base? == base
    pr.mergeable? == (mergeable == PullRequest::Mergeability::Mergeable)
    pr.checks_green? == [PullRequest::Checks::Success, PullRequest::Checks::None].include?(checks)

    Where
    mergeable                              | checks                       | standing                         | glyph | base
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Success | PullRequest::Standing::Mergeable | "✋"   | true
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::None    | PullRequest::Standing::Mergeable | "✋"   | true
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Pending | PullRequest::Standing::Pending   | "⏳"   | false
    PullRequest::Mergeability::Unknown     | PullRequest::Checks::Success | PullRequest::Standing::Pending   | "⏳"   | false
    PullRequest::Mergeability::Unknown     | PullRequest::Checks::Pending | PullRequest::Standing::Pending   | "⏳"   | false
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::Success | PullRequest::Standing::Red       | "❌"   | false
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Failure | PullRequest::Standing::Red       | "❌"   | false
    PullRequest::Mergeability::Unknown     | PullRequest::Checks::Failure | PullRequest::Standing::Red       | "❌"   | false
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::Pending | PullRequest::Standing::Red       | "❌"   | false
  end

  test "holdups name what keeps the PR from being a base, mergeability first: #{holdups.inspect}" do
    Expect
    pull_request(mergeable, checks).holdups == holdups

    Where
    mergeable                              | checks                       | holdups
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Success | []
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::None    | []
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::Success | ["conflicting"]
    PullRequest::Mergeability::Unknown     | PullRequest::Checks::Success | ["mergeability not yet computed"]
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Failure | ["checks failed"]
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Pending | ["checks running"]
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::Failure | ["conflicting", "checks failed"]
  end

  test "to_h is the stream's object — ref, url, head, title, the two facts, the standing and its glyph — and from_h reads it back" do
    Given
    pr = pull_request(PullRequest::Mergeability::Conflicting, PullRequest::Checks::Pending)

    When
    hash = pr.to_h

    Then
    hash == {
      "ref" => "d3mlabs/dev#30", "url" => URL, "head" => "ai/10-base", "title" => "Base",
      "mergeable" => "conflicting", "checks" => "pending", "standing" => "red", "glyph" => "❌",
    }
    PullRequest.from_h(JSON.parse(JSON.generate(hash))) == pr
    !PullRequest.from_h(hash).merged?
  end

  test "from_h refuses an object of another shape" do
    Expect
    error = assert_raises(KeyError) { PullRequest.from_h({ "url" => URL }) }
    error.message.include?("ref")
  end

  test "equality is by every member: the same PR read with its checks now green is another value" do
    Given
    pending = pull_request(PullRequest::Mergeability::Mergeable, PullRequest::Checks::Pending)
    green = pull_request(PullRequest::Mergeability::Mergeable, PullRequest::Checks::Success)

    Expect
    pending == pull_request(PullRequest::Mergeability::Mergeable, PullRequest::Checks::Pending)
    pending != green
    pending.hash != green.hash
  end
end
