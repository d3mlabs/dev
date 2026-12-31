# typed: false
# frozen_string_literal: true

require "dev/plan"

# A node's PR as the store hands it over, for a test that needs one and
# not its standing: its ref read off the URL (GitHub's `…/pull/<n>`), a
# title from the head, mergeable and green unless told — the base a
# dependent stacks on (dev#1180). A test about a PR's standing names the
# mergeability and checks it wants.
module PlanPullRequests
  module_function

  # @param url [String] `https://github.com/<owner>/<repo>/pull/<n>`
  # @param head [String] the head branch
  # @param merged [Boolean]
  # @param title [String] the PR's title; the head when unsaid
  # @param mergeable [Dev::Plan::PullRequest::Mergeability]
  # @param checks [Dev::Plan::PullRequest::Checks]
  # @param labels [Array<String>] the PR's labels; none unless told
  # @param patch_comment [String, nil] the comment the body points at for a workflow patch
  # @param head_commit [Dev::Plan::HeadCommit, nil] the last commit on the branch, as read with a 💥/❌ PR (dev#1338)
  # @param rework [Dev::Plan::ReworkCount, nil] the rework count comment, as read with a 💥/❌ PR
  # @return [Dev::Plan::PullRequest]
  def pull_request(
    url:, head:, merged: false, title: head,
    mergeable: Dev::Plan::PullRequest::Mergeability::Mergeable, checks: Dev::Plan::PullRequest::Checks::Success, labels: [],
    patch_comment: nil, head_commit: nil, rework: nil
  )
    match = %r{\Ahttps://github\.com/(?<owner_repo>[^/]+/[^/]+)/pull/(?<number>\d+)\z}.match(url)
    raise ArgumentError, "#{url.inspect} is not a PR URL" unless match

    Dev::Plan::PullRequest.new(
      url: url, ref: Dev::Plan::IssueRef.new(owner_repo: match[:owner_repo], number: Integer(match[:number])),
      head: head, title: title, merged: merged, mergeable: mergeable, checks: checks, labels: labels, patch_comment: patch_comment,
      head_commit: head_commit, rework: rework,
    )
  end

  # A rework count as the store reads one off a PR's comment (dev#1338).
  #
  # @param url [String] the PR's URL, the comment's page is under it
  # @param passes [Integer]
  # @param spent [Boolean]
  # @return [Dev::Plan::ReworkCount]
  def rework_count(url:, passes:, spent: false)
    Dev::Plan::ReworkCount.new(passes: passes, spent: spent, comment_id: 4242, comment_url: "#{url}#issuecomment-4242")
  end
end
