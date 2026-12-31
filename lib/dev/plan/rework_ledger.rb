# typed: strict
# frozen_string_literal: true

require_relative "issue_ref"
require_relative "issues"
require_relative "pull_request"
require_relative "rework_count"

module Dev
  module Plan
    # The writer of a PR's rework count (dev#1338): one comment on the PR,
    # posted at the first rework pass the driver dispatches and edited
    # in place at each after it, its marker the count `ReworkCount`
    # reads back — the count is GitHub's fact, read with the PR, never
    # the driver's memory. Three writes: `count`, one more pass spent;
    # `spend`, the cap reached — the comment names the last failure and
    # the marker says `spent`, so the next pass writes it no second
    # time; `reset`, `dev plan resume <node>`'s — the passes back to none.
    # Each edit's readback is the port's verdict (`Issues#edit_comment`):
    # a comment gone meanwhile is a failed write, never a silent no-op.
    class ReworkLedger
      extend T::Sig

      # A PR with no count was asked to mark its cap spent: a dev bug —
      # the derivation spends a cap only over a count it read.
      class NoCountError < ArgumentError; end

      # What the comment opens with, after its marker.
      GLYPH = "🔁"

      # @param issues [Issues] the port the comment is written and read through
      sig { params(issues: Issues).void }
      def initialize(issues:)
        @issues = issues
      end

      # One more rework pass spent on the PR: the count comment posted
      # at the first, edited at each after it.
      #
      # @param pull_request [PullRequest] the PR the pass reworks
      # @param node [IssueRef] the node it builds
      # @param cap [Integer] the passes the driver may spend
      # @return [ReworkCount] the count as written
      # @raise [Issues::Error] when the write fails
      sig { params(pull_request: PullRequest, node: IssueRef, cap: Integer).returns(ReworkCount) }
      def count(pull_request, node:, cap:)
        passes = pull_request.rework_passes + 1
        body = counted_body(passes, cap, pull_request, node)
        current = pull_request.rework
        if current
          @issues.edit_comment(pull_request.ref, current.comment_id, body)
          ReworkCount.new(passes: passes, spent: false, comment_id: current.comment_id, comment_url: current.comment_url)
        else
          posted = @issues.comment(pull_request.ref, body)
          ReworkCount.new(passes: passes, spent: false, comment_id: posted.id, comment_url: posted.url)
        end
      end

      # The cap spent: the count comment edited to name the last failure
      # — the PR's standing, what it waits on — and the ways out.
      #
      # @param pull_request [PullRequest] the PR, its count at the cap
      # @param node [IssueRef] the node it builds
      # @param cap [Integer] the cap spent
      # @return [void]
      # @raise [Issues::Error] when the write fails
      # @raise [NoCountError] a PR with no count to spend
      sig { params(pull_request: PullRequest, node: IssueRef, cap: Integer).void }
      def spend(pull_request, node:, cap:)
        current = pull_request.rework
        raise NoCountError, "#{pull_request.url} carries no rework count to mark spent" if current.nil?

        standing = pull_request.standing
        body = <<~MARKDOWN.strip
          #{ReworkCount.marker(passes: current.passes, spent: true)}
          #{GLYPH} rework cap spent — #{current.passes} of #{cap} passes, the PR still #{standing.glyph} #{standing.serialize} (#{pull_request.holdups.join(" and ")}).
          The driver starts no pass on it: `dev plan resume #{node}` resets the count, `dev plan rework #{node}` asks one more pass.
        MARKDOWN
        @issues.edit_comment(pull_request.ref, current.comment_id, body)
      end

      # The count back to none — `dev plan resume <node>`'s reset — found
      # among the PR's comments, so a count the store did not read with
      # the PR (one whose standing is no rework's now) resets too.
      #
      # @param pull_request [PullRequest] the node's open PR
      # @param node [IssueRef] the node
      # @return [Boolean] whether a count stood to reset: none, or one already at no passes, is nothing written
      # @raise [Issues::Error] when the read or the write fails
      sig { params(pull_request: PullRequest, node: IssueRef).returns(T::Boolean) }
      def reset(pull_request, node:)
        current = ReworkCount.find(@issues.comments(pull_request.ref))
        return false if current.nil? || (current.passes.zero? && !current.spent?)

        body = <<~MARKDOWN.strip
          #{ReworkCount.marker(passes: 0)}
          #{GLYPH} rework count reset by `dev plan resume #{node}` — the driver's passes on this PR start over.
        MARKDOWN
        @issues.edit_comment(pull_request.ref, current.comment_id, body)
        true
      end

      private

      # @param passes [Integer] the passes spent, this one counted
      # @param cap [Integer]
      # @param pull_request [PullRequest]
      # @param node [IssueRef]
      # @return [String] the comment's markdown
      sig { params(passes: Integer, cap: Integer, pull_request: PullRequest, node: IssueRef).returns(String) }
      def counted_body(passes, cap, pull_request, node)
        standing = pull_request.standing
        <<~MARKDOWN.strip
          #{ReworkCount.marker(passes: passes)}
          #{GLYPH} rework #{passes} of #{cap} — `dev plan build-node --rework` on this #{standing.glyph} #{standing.serialize} PR (#{pull_request.holdups.join(" and ")}).
          `dev plan resume #{node}` resets the count.
        MARKDOWN
      end
    end
  end
end
