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
  # @return [Dev::Plan::PullRequest]
  def pull_request(
    url:, head:, merged: false, title: head,
    mergeable: Dev::Plan::PullRequest::Mergeability::Mergeable, checks: Dev::Plan::PullRequest::Checks::Success, labels: [],
    patch_comment: nil
  )
    match = %r{\Ahttps://github\.com/(?<owner_repo>[^/]+/[^/]+)/pull/(?<number>\d+)\z}.match(url)
    raise ArgumentError, "#{url.inspect} is not a PR URL" unless match

    Dev::Plan::PullRequest.new(
      url: url, ref: Dev::Plan::IssueRef.new(owner_repo: match[:owner_repo], number: Integer(match[:number])),
      head: head, title: title, merged: merged, mergeable: mergeable, checks: checks, labels: labels, patch_comment: patch_comment,
    )
  end
end
