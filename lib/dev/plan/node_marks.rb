# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "build_stamp"
require_relative "fork_point_marker"
require_relative "node"
require_relative "node_job"
require_relative "workflows_patch"

module Dev
  module Plan
    # The words a node's pass leaves on GitHub (plans#104, *every node
    # outcome leaves a durable mark*): the one comment per pass — posted
    # as the start comment, a blockquote of up to three lines saying this
    # node is being built, from where and for whom, and edited into its
    # terminal form in the same shape (✅ Built with the PR, ✅ Closed as
    # not planned, ❌ Failed naming the worktree it kept) — the
    # not-planned closure's reason, and the PR's title and body with its
    # stamp. Pure text over the job's facts; of it all, only the workflow
    # patch under the built comment's marker is ever read back by dev
    # (`apply-workflows`, dev#1181).
    class NodeMarks
      extend T::Sig

      BUILDING = "⏳ Building"
      BUILT = "✅ Built"
      NOT_PLANNED = "✅ Closed as not planned"
      FAILED = "❌ Failed"
      NO_CHANGES = "➖ No changes"
      WORKTREE_LINE = "worktree: %<path>s"
      RUN_LINK = "⚙️ [workflow run](%<url>s)"
      # The built comment's third line when the pass withheld a workflow
      # patch: what waits, and the verb that pushes it.
      PATCH_LINE = "🧩 Workflow patch – the changes under `.github/workflows/` await an operator: `dev plan apply-workflows %<url>s`"
      # The same line when the patch does not fit the comment: where it
      # went instead of a truncated patch.
      PATCH_TOO_LARGE = "🧩 Workflow patch – the changes under `.github/workflows/` (%<size>d characters) exceed what a comment " \
        "holds; the patch is in the job log — rebuild the node with `dev plan build-node … --local`, or apply it by hand"
      # The PR body's line under the same condition, pointing at the comment.
      PATCH_BODY_LINE = "🧩 The changes under `.github/workflows/` await an operator's push — `dev plan apply-workflows` on this PR; " \
        "the patch is in %<comment_url>s."
      # GitHub's cap on a comment body, in characters.
      COMMENT_LIMIT = 65_536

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
      # PR's reference. A pass that withheld a workflow patch (dev#1181)
      # adds a 🧩 line naming the verb that pushes it, and the patch under
      # the marker below the blockquote; a patch the comment cannot hold
      # (GitHub's 65,536 characters) is said to be in the job log instead
      # — never truncated.
      #
      # @param pull_request_url [String]
      # @param patch [WorkflowsPatch, nil] the workflow diff the pass withheld
      # @return [String]
      sig { params(pull_request_url: String, patch: T.nilable(WorkflowsPatch)).returns(String) }
      def built_comment(pull_request_url, patch: nil)
        return blockquote([headline(BUILT), pull_request_url]) if patch.nil?

        head = blockquote([headline(BUILT), pull_request_url, format(PATCH_LINE, url: pull_request_url)])
        full = "#{head}\n\n#{patch.section}"
        return full if full.size <= COMMENT_LIMIT

        blockquote([headline(BUILT), pull_request_url, format(PATCH_TOO_LARGE, size: patch.diff.size)])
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
      # fork-point marker, which its `/build` rebases the PR from. When a
      # workflow patch waits (dev#1181), a line says so and points at the
      # comment holding it, with a pointer the board's Enter opens.
      #
      # @param stamp [BuildStamp]
      # @param patch_comment_url [String, nil] the pass's comment, when it holds a workflow patch
      # @return [String]
      sig { params(stamp: BuildStamp, patch_comment_url: T.nilable(String)).returns(String) }
      def pull_request_body(stamp, patch_comment_url: nil)
        patch_lines = patch_comment_url.nil? ? [] : [format(PATCH_BODY_LINE, comment_url: patch_comment_url), WorkflowsPatch.pointer(patch_comment_url), ""]
        lines = [
          "Implements #{issue_url(@node.ref)}.",
          "",
          "Requested by @#{@job.requester}.",
          "",
          *patch_lines,
          "Closes #{@node.ref}",
          "",
          stamp.to_s,
          ForkPointMarker.of(stamp).to_s,
        ]
        "#{lines.join("\n")}\n"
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
