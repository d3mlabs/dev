# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/plan_pull_requests"

# A node's PR and what it waits on (dev#1180): the mergeability and
# checks GitHub read make its standing — the glyph of its row — and
# whether a dependent may stack on it. Under `workflows-patch` (dev#1181)
# a workflow diff awaits an operator's push: the PR is no base whatever
# GitHub says of its head. A head that does not merge is its own standing
# (plans#128), ahead of a failed check: a conflicting PR with red checks
# reads 💥, and `holdups` still names both.
transform!(RSpock::AST::Transformation)
class Dev::Plan::PullRequestTest < Minitest::Test
  PullRequest = Dev::Plan::PullRequest
  URL = "https://github.com/d3mlabs/dev/pull/30"

  def pull_request(mergeable, checks, labels: [])
    PlanPullRequests.pull_request(url: URL, head: "ai/10-base", title: "Base", mergeable: mergeable, checks: checks, labels: labels)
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
    mergeable                              | checks                       | standing                           | glyph | base
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Success | PullRequest::Standing::Mergeable   | "✋"   | true
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::None    | PullRequest::Standing::Mergeable   | "✋"   | true
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Pending | PullRequest::Standing::Pending     | "⏳"   | false
    PullRequest::Mergeability::Unknown     | PullRequest::Checks::Success | PullRequest::Standing::Pending     | "⏳"   | false
    PullRequest::Mergeability::Unknown     | PullRequest::Checks::Pending | PullRequest::Standing::Pending     | "⏳"   | false
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::Success | PullRequest::Standing::Conflicting | "💥"   | false
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::None    | PullRequest::Standing::Conflicting | "💥"   | false
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::Pending | PullRequest::Standing::Conflicting | "💥"   | false
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::Failure | PullRequest::Standing::Conflicting | "💥"   | false
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Failure | PullRequest::Standing::Red         | "❌"   | false
    PullRequest::Mergeability::Unknown     | PullRequest::Checks::Failure | PullRequest::Standing::Red         | "❌"   | false
  end

  test "a rebase alone mends a PR that conflicts with no check failed — #{mergeable.serialize} and checks #{checks.serialize}: #{rebase_alone} (dev#1378)" do
    Expect
    pull_request(mergeable, checks).rebase_alone? == rebase_alone

    Where
    mergeable                              | checks                       | rebase_alone
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::Success | true
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::Pending | true
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::None    | true
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::Failure | false
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Success | false
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Failure | false
    PullRequest::Mergeability::Unknown     | PullRequest::Checks::Success | false
    PullRequest::Mergeability::Unknown     | PullRequest::Checks::Failure | false
  end

  test "every standing has a glyph of its own, serialized as its word" do
    Expect
    PullRequest::Standing.values.map(&:serialize) == ["patch", "pending", "conflicting", "red", "mergeable"]
    PullRequest::Standing.values.map(&:glyph) == ["🧩", "⏳", "💥", "❌", "✋"]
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

  test "under `workflows-patch` a #{mergeable.serialize}, checks #{checks.serialize} PR stands patch (🧩), is no base, and says so first" do
    Given
    pr = pull_request(mergeable, checks, labels: ["enhancement", PullRequest::WORKFLOWS_PATCH_LABEL])

    Expect
    pr.workflows_patch?
    pr.standing == PullRequest::Standing::Patch
    pr.standing.glyph == "🧩"
    pr.base? == false
    pr.holdups == ["workflow patch awaits an operator push", *rest]
    pr.caption == "Base — workflow patch awaits an operator push — #{URL}"

    Where
    mergeable                              | checks                       | rest
    PullRequest::Mergeability::Mergeable   | PullRequest::Checks::Success | []
    PullRequest::Mergeability::Conflicting | PullRequest::Checks::Pending | ["conflicting", "checks running"]
  end

  test "without the label the caption is the title and the page, and another label is no patch" do
    Expect
    pull_request(PullRequest::Mergeability::Mergeable, PullRequest::Checks::Success, labels: ["enhancement"]).caption == "Base — #{URL}"
    !pull_request(PullRequest::Mergeability::Mergeable, PullRequest::Checks::Success, labels: ["enhancement"]).workflows_patch?
  end

  test "to_h is the stream's object — ref, url, head, title, the facts, the standing and its glyph — and from_h reads it back" do
    Given
    pr = pull_request(PullRequest::Mergeability::Conflicting, PullRequest::Checks::Pending)

    When
    hash = pr.to_h

    Then
    hash == {
      "ref" => "d3mlabs/dev#30", "url" => URL, "head" => "ai/10-base", "title" => "Base",
      "mergeable" => "conflicting", "checks" => "pending", "workflows_patch" => false, "patch_comment" => nil,
      "standing" => "conflicting", "glyph" => "💥", "head_commit" => nil, "rework" => nil,
    }
    PullRequest.from_h(JSON.parse(JSON.generate(hash))) == pr
    !PullRequest.from_h(hash).merged?
    pr.detail_page == URL
  end

  # dev#1338: the rework facts ride the object once read — the head
  # commit and the count — and a record a dev before them wrote reads
  # back without them.
  test "to_h carries the rework facts read with a 💥/❌ PR, from_h reads them back, and an object without the keys reads none" do
    Given
    head_commit = Dev::Plan::HeadCommit.new(author: "JPDuchesne", pass: true)
    count = Dev::Plan::ReworkCount.new(passes: 2, spent: false, comment_id: 77, comment_url: "#{URL}#issuecomment-77")
    pr = pull_request(PullRequest::Mergeability::Mergeable, PullRequest::Checks::Failure).with_rework_facts(head_commit: head_commit, rework: count)

    When
    hash = pr.to_h
    older = hash.reject { |key, _| %w[head_commit rework].include?(key) }

    Then
    hash.values_at("head_commit", "rework") == [{ "author" => "JPDuchesne", "pass" => true }, { "passes" => 2, "spent" => false, "comment_id" => 77, "comment_url" => "#{URL}#issuecomment-77" }]
    PullRequest.from_h(JSON.parse(JSON.generate(hash))) == pr
    pr.rework_passes == 2
    PullRequest.from_h(older).head_commit.nil?
    PullRequest.from_h(older).rework.nil?
    PullRequest.from_h(older).rework_passes.zero?
    pr != pull_request(PullRequest::Mergeability::Mergeable, PullRequest::Checks::Failure)
  end

  test "to_h carries `workflows_patch: true` and the patch comment under the label, from_h reads them back, and the detail page is the comment" do
    Given
    comment = "https://github.com/d3mlabs/dev/issues/10#issuecomment-7"
    pr = PlanPullRequests.pull_request(
      url: URL, head: "ai/10-base", title: "Base", labels: [PullRequest::WORKFLOWS_PATCH_LABEL], patch_comment: comment,
    )

    When
    hash = pr.to_h

    Then
    hash.values_at("workflows_patch", "patch_comment", "standing", "glyph") == [true, comment, "patch", "🧩"]
    PullRequest.from_h(JSON.parse(JSON.generate(hash))) == pr
    pr.detail_page == comment
  end

  test "the detail page is the PR when the label is on but the body points at no comment, or the pointer outlived the label" do
    Given
    comment = "https://github.com/d3mlabs/dev/issues/10#issuecomment-7"

    Expect
    pull_request(PullRequest::Mergeability::Mergeable, PullRequest::Checks::Success, labels: [PullRequest::WORKFLOWS_PATCH_LABEL]).detail_page == URL
    PlanPullRequests.pull_request(url: URL, head: "ai/10-base", patch_comment: comment).detail_page == URL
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
