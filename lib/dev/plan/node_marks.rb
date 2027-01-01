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
    # as the start comment, a blockquote of four lines saying this node
    # is being built, from where, for whom and as whom, and edited into its
    # terminal form in the same shape (✅ Built with the PR, ✅ Closed as
    # completed, ❌ Failed naming the worktree it kept) — the completed
    # closure's reason, and the PR's title and body with its stamp. A
    # rework pass (dev#1333) starts as ⏳ Reworking and ends ✅ Built with
    # the PR and, under it, what its rebase came to. Pure text over the
    # job's facts; of it all, only the workflow patch under the built
    # comment's marker is ever read back by dev (`apply-workflows`,
    # dev#1181).
    class NodeMarks
      extend T::Sig

      BUILDING = "⏳ Building"
      REWORKING = "⏳ Reworking"
      BUILT = "✅ Built"
      COMPLETED = "✅ Closed as completed"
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

      # What a rework's rebase came to (dev#1333), as the built comment's
      # line under the PR's says it — and whether the agent's turn
      # followed it (dev#1378): a 💥-only PR whose rebase applied cleanly
      # is pushed without one.
      class Rebased < T::Struct
        extend T::Sig

        # What the line ends on when the pass was a rebase alone.
        NO_AGENT_TURN = "no agent turn"

        # @return [String] the base the branch was rebased onto
        const :base, String
        # @return [Array<String>] the paths the rebase stopped on, resolved; none for a clean one
        const :conflicts, T::Array[String]
        # @return [Boolean] whether the agent's rework turn ran after the rebase
        const :agent_turn, T::Boolean, default: true

        # @return [String] `rebased onto <base> — N conflicts resolved (<paths>)`, or `rebased onto <base> cleanly`,
        #   ending ` — no agent turn` when the pass was the rebase alone
        sig { returns(String) }
        def line
          rebased = if conflicts.empty?
            "rebased onto #{base} cleanly"
          else
            "rebased onto #{base} — #{conflicts.size} conflict#{"s" unless conflicts.size == 1} resolved (#{conflicts.join(", ")})"
          end
          agent_turn ? rebased : "#{rebased} — #{NO_AGENT_TURN}"
        end
      end

      # @param job [NodeJob]
      # @param node [Node]
      sig { params(job: NodeJob, node: Node).void }
      def initialize(job:, node:)
        @job = job
        @node = node
      end

      # The start comment: this run and its dispatch id; the driver's
      # command, the plan as a link and the driver's run — or, for a laptop
      # driver, whose machine it ran on, the driver's; the requester —
      # every login, as the PR's `Requested by` names them (dev#1298) —
      # and the identity the driver drove as (plans#139) — a node started
      # by a relay that is not its driver reads off this line — all in
      # backticks: attribution, no mention. A rework pass starts as ⏳
      # Reworking.
      #
      # @return [String]
      sig { returns(String) }
      def start_comment
        blockquote([
          headline(@job.rework ? REWORKING : BUILDING),
          "🎮 Driven by `#{@job.driver_command}` #{driven_from}",
          "🗣️ Requested by #{@job.requester.backticked}",
          "🪪 Driver `@#{@job.driver}`",
        ])
      end

      # The built mark the start comment is edited into: the run, and the
      # PR on the second line — a bare URL, which GitHub renders as the
      # PR's reference. A rework's (dev#1333) adds what its rebase came to
      # under the PR. A pass that withheld a workflow patch (dev#1181)
      # adds a 🧩 line naming the verb that pushes it, and the patch under
      # the marker below the blockquote; a patch the comment cannot hold
      # (GitHub's 65,536 characters) is said to be in the job log instead
      # — never truncated.
      #
      # @param pull_request_url [String]
      # @param patch [WorkflowsPatch, nil] the workflow diff the pass withheld
      # @param rebased [Rebased, nil] what a rework's rebase came to
      # @return [String]
      sig { params(pull_request_url: String, patch: T.nilable(WorkflowsPatch), rebased: T.nilable(Rebased)).returns(String) }
      def built_comment(pull_request_url, patch: nil, rebased: nil)
        lines = [headline(BUILT), pull_request_url, rebased&.line].compact
        return blockquote(lines) if patch.nil?

        full = "#{blockquote(lines + [format(PATCH_LINE, url: pull_request_url)])}\n\n#{patch.section}"
        return full if full.size <= COMMENT_LIMIT

        blockquote(lines + [format(PATCH_TOO_LARGE, size: patch.diff.size)])
      end

      # The completed mark the start comment is edited into (dev#1244);
      # the agent's reason is the separate comment under it
      # (#completion_comment).
      #
      # @return [String]
      sig { returns(String) }
      def completed_comment
        blockquote([headline(COMPLETED)])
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

      # The reason the node was closed as completed without a change: the
      # agent's `Complete:` line, under the ➖ mark. A completion without
      # a reason does not parse, so there is always one to carry.
      #
      # @param reason [String] the `Completion`'s reason
      # @return [String]
      sig { params(reason: String).returns(String) }
      def completion_comment(reason)
        "#{blockquote([headline(NO_CHANGES)])}\n\n#{reason}"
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
          "Requested by #{@job.requester.mention}.",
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
      # the log is gone. A pass that was a rebase alone (dev#1378) says so
      # where the model would be: none ran.
      #
      # @param stamp [BuildStamp]
      # @param result [String] the result line
      # @param rebase_alone [Boolean] whether the pass ran no agent turn
      # @return [String]
      sig { params(stamp: BuildStamp, result: String, rebase_alone: T::Boolean).returns(String) }
      def job_summary(stamp, result:, rebase_alone: false)
        <<~SUMMARY
          ### `dev plan build-node #{@job.plan} #{@job.node}`

          - #{result}
          - model: `#{model_line(stamp, rebase_alone)}`
          - base: `#{stamp.base}`
          - parent `synced_at`: `#{stamp.parent_synced_at || "none"}`
          - dispatch: `#{@job.dispatch_id}`
        SUMMARY
      end

      private

      # @param stamp [BuildStamp]
      # @param rebase_alone [Boolean]
      # @return [String] the model that built the pass; what a rebase alone
      #   spells instead (`none — a rebase alone, no agent turn`)
      sig { params(stamp: BuildStamp, rebase_alone: T::Boolean).returns(String) }
      def model_line(stamp, rebase_alone)
        return "#{BuildStamp::NONE} — a rebase alone, #{Rebased::NO_AGENT_TURN}" if rebase_alone

        stamp.model || "unreported by the provider"
      end

      # Every mark's first line: the mark, this run and the dispatch id.
      #
      # @param mark [String] one of the glyph-led marks above
      # @return [String]
      sig { params(mark: String).returns(String) }
      def headline(mark)
        "#{mark} – #{run_or_machine} · dispatch #{@job.dispatch_id}"
      end

      # @return [String] this run as a link, or the machine the pass ran
      #   on — the driver's, the identity this machine drives as
      sig { returns(String) }
      def run_or_machine
        url = @job.run_url
        url ? format(RUN_LINK, url: url) : on_machine
      end

      # @return [String] the plan as a link and the driver's run, or the
      #   driver's machine for a laptop driver
      sig { returns(String) }
      def driven_from
        url = @job.driver_run
        return on_machine if url.nil?

        "on [`#{@job.plan}`](#{issue_url(@job.plan)}) – #{format(RUN_LINK, url: url)}"
      end

      # Whose machine a pass with no run ran on: the driver's — the
      # requester may be a human who ran nothing (dev#1298).
      #
      # @return [String]
      sig { returns(String) }
      def on_machine
        "on #{@job.driver}'s machine"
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
