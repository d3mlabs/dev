# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "build_stamp"
require_relative "fork_point_marker"
require_relative "node"
require_relative "node_job"

module Dev
  module Plan
    # The words a node's pass leaves on GitHub (plans#104, *every node
    # outcome leaves a durable mark*): the one comment per pass — posted
    # as the start comment, a blockquote of up to three lines saying this
    # node is being built, from where and for whom, and edited into its
    # terminal form in the same shape (✅ Built with the PR, ✅ Closed as
    # not planned, ❌ Failed naming the worktree it kept) — the
    # not-planned closure's reason, and the PR's title and body with its
    # stamp. Pure text over the job's facts; nothing here is ever read
    # back by dev.
    class NodeMarks
      extend T::Sig

      BUILDING = "⏳ Building"
      BUILT = "✅ Built"
      NOT_PLANNED = "✅ Closed as not planned"
      FAILED = "❌ Failed"
      NO_CHANGES = "➖ No changes"
      WORKTREE_LINE = "worktree: %<path>s"
      RUN_LINK = "⚙️ [workflow run](%<url>s)"

      # @param job [NodeJob]
      # @param node [Node]
      sig { params(job: NodeJob, node: Node).void }
      def initialize(job:, node:)
        @job = job
        @node = node
      end

      # The start comment: this run and its dispatch id; the driver's
      # command, the plan as a link and the driver's run — or, for a laptop
      # driver, whose machine it ran on; the requester in backticks —
      # attribution, no mention.
      #
      # @return [String]
      sig { returns(String) }
      def start_comment
        blockquote([
          headline(BUILDING),
          "🎮 Driven by `#{@job.driver_command}` #{driven_from}",
          "🗣️ Requested by `@#{@job.requester}`",
        ])
      end

      # The built mark the start comment is edited into: the run, and the
      # PR on the second line — a bare URL, which GitHub renders as the
      # PR's reference.
      #
      # @param pull_request_url [String]
      # @return [String]
      sig { params(pull_request_url: String).returns(String) }
      def built_comment(pull_request_url)
        blockquote([headline(BUILT), pull_request_url])
      end

      # The not-planned mark the start comment is edited into; the agent's
      # account is the separate comment under it (#no_changes_comment).
      #
      # @return [String]
      sig { returns(String) }
      def not_planned_comment
        blockquote([headline(NOT_PLANNED)])
      end

      # The failure mark: the run, the reason's first line, and the
      # worktree the pass kept for the operator to read, when it left one.
      #
      # @param reason [String] the error's message
      # @param worktree [Pathname, nil] the kept worktree
      # @return [String]
      sig { params(reason: String, worktree: T.nilable(Pathname)).returns(String) }
      def failed_comment(reason, worktree: nil)
        first_line = reason.lines.first.to_s.strip
        blockquote([
          headline(FAILED),
          (first_line unless first_line.empty?),
          (format(WORKTREE_LINE, path: worktree) if worktree),
        ].compact)
      end

      # The reason the node was closed as not planned: the agent's own
      # account of why nothing changed, under the mark.
      #
      # @param account [String] the agent's final text
      # @return [String]
      sig { params(account: String).returns(String) }
      def no_changes_comment(account)
        text = account.strip
        body = text.empty? ? "(the agent left no account of why)" : text
        "#{blockquote([headline(NO_CHANGES)])}\n\n#{body}"
      end

      # @return [String] the PR's title: the node's
      sig { returns(String) }
      def pull_request_title
        @node.title
      end

      # The PR body: what it implements, who asked, the closing keyword,
      # the stamp (which carries the parent's `synced_at`) and ai-flow's
      # fork-point marker, which its `/build` rebases the PR from.
      #
      # @param stamp [BuildStamp]
      # @return [String]
      sig { params(stamp: BuildStamp).returns(String) }
      def pull_request_body(stamp)
        <<~BODY
          Implements #{issue_url(@node.ref)}.

          Requested by @#{@job.requester}.

          Closes #{@node.ref}

          #{stamp}
          #{ForkPointMarker.of(stamp)}
        BODY
      end

      # The job summary's markdown: the facts the summary page keeps once
      # the log is gone.
      #
      # @param stamp [BuildStamp]
      # @param result [String] the result line
      # @return [String]
      sig { params(stamp: BuildStamp, result: String).returns(String) }
      def job_summary(stamp, result:)
        <<~SUMMARY
          ### `dev plan build-node #{@job.plan} #{@job.node}`

          - #{result}
          - model: `#{stamp.model || "unreported by the provider"}`
          - base: `#{stamp.base}`
          - parent `synced_at`: `#{stamp.parent_synced_at || "none"}`
          - dispatch: `#{@job.dispatch_id}`
        SUMMARY
      end

      private

      # Every mark's first line: the mark, this run and the dispatch id.
      #
      # @param mark [String] one of the glyph-led marks above
      # @return [String]
      sig { params(mark: String).returns(String) }
      def headline(mark)
        "#{mark} – #{run_or_machine} · dispatch #{@job.dispatch_id}"
      end

      # @return [String] this run as a link, or the requester's machine
      sig { returns(String) }
      def run_or_machine
        url = @job.run_url
        url ? format(RUN_LINK, url: url) : "on #{@job.requester}'s machine"
      end

      # @return [String] the plan as a link and the driver's run, or the
      #   requester's machine for a laptop driver
      sig { returns(String) }
      def driven_from
        url = @job.driver_run
        return "on #{@job.requester}'s machine" if url.nil?

        "on [`#{@job.plan}`](#{issue_url(@job.plan)}) – #{format(RUN_LINK, url: url)}"
      end

      sig { params(ref: IssueRef).returns(String) }
      def issue_url(ref)
        "https://github.com/#{ref.owner_repo}/issues/#{ref.number}"
      end

      sig { params(lines: T::Array[String]).returns(String) }
      def blockquote(lines)
        lines.map { |line| "> #{line}" }.join("\n")
      end
    end
  end
end
