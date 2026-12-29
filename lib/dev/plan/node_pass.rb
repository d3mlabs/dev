# typed: strict
# frozen_string_literal: true

require "stringio"
require_relative "../agent/accessor"
require_relative "../ui"
require_relative "brief_assembler"
require_relative "build_stamp"
require_relative "completion"
require_relative "derivation"
require_relative "github_issues"
require_relative "github_pull_requests"
require_relative "graph_reader"
require_relative "node"
require_relative "node_checkout"
require_relative "node_job"
require_relative "node_marks"
require_relative "node_worktree"
require_relative "issue_ref"
require_relative "provenance"
require_relative "pull_request"
require_relative "reach"
require_relative "state"
require_relative "store"
require_relative "workflows_patch"
require_relative "worktree_toolchain"

module Dev
  module Plan
    # One node's agent pass (plans#104, *what a node job receives*, *every
    # node outcome leaves a durable mark*): read the plan's reach, refuse
    # a node that is not ready, mark the node as building, then — in a
    # worktree of the node repo added for this pass alone (dev#1143) —
    # stand on the node's bases, make the tree runnable, hand the agent
    # the brief, and leave exactly one terminal mark: a PR on the node's
    # branch with the requester as reviewer, a completed closure under
    # the agent's `Complete:` reason, or the failure's reason. A pass has
    # two ends (dev#1244): the PR, or the completion the agent stated; a
    # pass that changed nothing and stated none fails, the node left
    # open under its ❌ — never closed as not planned. The worktree goes
    # once the mark is on GitHub; a failed pass keeps it, and the mark
    # names its path.
    #
    # The pass leaves one comment on the node (dev#1144): posted as ⏳
    # when it starts and edited in place into its terminal form — ✅ Built
    # with the PR, ✅ Closed as completed, ❌ Failed with the reason. A
    # comment gone by then (deleted meanwhile) gets the mark appended
    # instead; a mark never fails the pass. A failure is also a label
    # (plans#133, *the failure is a mark on the node*): `failed` goes on
    # the node beside its ❌ and comes off at the next pass's ⏳, each
    # write judged by the labels read back, since every surface derives
    # the node's state from it. Nothing else is read back: state derives
    # from the run, the PR and the closure.
    #
    # A pass under the App identity — a dispatched job, whose token the
    # App minted — cannot push `.github/workflows/**` (dev#1181): the
    # agent's changes there are withheld from the commit, left as a patch
    # under the built comment's marker, and the PR labelled
    # `workflows-patch` until `dev plan apply-workflows` pushes them with
    # an operator's credentials. A `--local` pass pushes as the operator
    # and commits everything.
    class NodePass
      extend T::Sig

      # The node carries the `manual` label: a human step, never built.
      class ManualNodeError < RuntimeError; end

      # A label the pass writes — `workflows-patch` on the PR, `failed` on
      # the node — did not read back as written.
      class LabelError < RuntimeError; end

      # The node is not ready — built, done, blocked, held, failed — so
      # the pass would be a second one or a premature one.
      class NotReadyError < RuntimeError; end

      # The node is not a node of the plan given.
      class NotANodeError < RuntimeError; end

      # The agent's turn ended other than by completing (a refusal, a
      # cancelled turn): no result to judge.
      class AgentStoppedError < RuntimeError; end

      # The agent's turn completed with neither end of a pass: no staged
      # change to open a PR from, and no `Complete:` line to close the
      # node on (dev#1244). The node stays open under the ❌ mark for a
      # person to read.
      class NoOutcomeError < RuntimeError; end

      # What the ❌ mark says of a pass that left neither end.
      NO_OUTCOME = "the agent changed nothing and stated no completion"

      # The verb the project's `agent: models:` is read for.
      VERB = "build-node"
      COMMIT_SUBJECT = "dev plan build-node: %<title>s"
      # What the result line says when the ⏳ comment could not be edited
      # and the terminal mark is a comment of its own.
      MARK_APPENDED = "the ⏳ comment could not be edited, so the mark is a new comment"

      # What the pass left.
      class Result < T::Struct
        # @return [String, nil] the PR's URL; nil for a closure
        const :pull_request_url, T.nilable(String)
        # @return [String, nil] the resolved model id
        const :model, T.nilable(String)
        # @return [String] the result line as noted
        const :line, String
        # @return [WorkflowsPatch, nil] the workflow diff withheld from the commit
        const :workflows_patch, T.nilable(WorkflowsPatch), default: nil
      end

      # @param ui [Dev::Ui]
      # @param graph_reader [GraphReader] where the plan's reach is read
      # @param store [Store] where ancestors beyond the reach are read
      # @param issues [GithubIssues] the node's comments and closure
      # @param pull_requests [GithubPullRequests] the PR and the blockers' PRs
      # @param provenance [Provenance] the gate on bodies entering the brief by edge
      # @param checkout [NodeCheckout] the node repo's checkout, read for its common dir and remote
      # @param toolchain [WorktreeToolchain] what makes the worktree runnable before the agent
      # @param agent [Dev::Agent::Accessor] the agent launcher
      # @param err [IO, StringIO] where the agent's stream lands (the terminal's stderr)
      sig do
        params(
          ui: Dev::Ui,
          graph_reader: GraphReader,
          store: Store,
          issues: T.untyped,
          pull_requests: T.untyped,
          provenance: Provenance,
          checkout: NodeCheckout,
          toolchain: WorktreeToolchain,
          agent: Dev::Agent::Accessor,
          err: T.any(IO, StringIO),
        ).void
      end
      def initialize(ui:, graph_reader:, store:, issues:, pull_requests:, provenance:, checkout:, toolchain:, agent:, err: $stderr)
        @ui = ui
        @graph_reader = graph_reader
        @issues = issues
        @pull_requests = pull_requests
        @checkout = checkout
        @toolchain = toolchain
        @agent = agent
        @err = err
        @assembler = T.let(BriefAssembler.new(store: store, pull_requests: pull_requests, provenance: provenance), BriefAssembler)
      end

      # @param job [NodeJob] the job's facts
      # @return [Result]
      # @raise [ManualNodeError, NotReadyError, NotANodeError] a preflight refusal, before any mark
      # @raise [LabelError] the `failed` label did not read back as written — at the ⏳ step, marked ❌
      #   like any failure; at the ❌ step, raised in the failure's place with it as the cause
      # @raise [NoOutcomeError] the agent changed nothing and stated no completion — marked ❌ like any failure
      # @raise [StandardError] anything after the start comment, re-raised once the ❌ mark is left
      sig { params(job: NodeJob).returns(Result) }
      def call(job)
        reach = @ui.spin("Reading #{job.plan}'s reach off GitHub") { @graph_reader.reach(job.plan) }
        node = node_of(reach, job)
        refuse_unless_ready(reach, node)
        marks = NodeMarks.new(job: job, node: node)
        comment = @ui.spin("Marking #{node.ref} as building") { @issues.comment(node.ref, marks.start_comment) }
        begin
          clear_failed(node)
          build(job, reach, node, marks, comment)
        rescue StandardError => e
          kept = kept_worktree(node)
          finish_mark(node, comment, marks.failed_comment(e.message, worktree: kept))
          mark_failed(node)
          @ui.note("worktree kept at #{kept} — `dev plan build-node` again replaces it.") if kept
          raise
        end
      end

      private

      # @param reach [Reach]
      # @param job [NodeJob]
      # @return [Node] the node, a node of the plan or the plan itself as a leaf
      # @raise [NotANodeError]
      sig { params(reach: Reach, job: NodeJob).returns(Node) }
      def node_of(reach, job)
        return reach.node(job.plan) if job.node == job.plan

        plan = reach.plans.fetch(job.plan)
        raise NotANodeError, "#{job.node} is not a node of #{job.plan}" unless plan.include?(job.node)

        plan.node(job.node)
      end

      # @param reach [Reach]
      # @param node [Node]
      # @return [void]
      # @raise [ManualNodeError, NotReadyError]
      sig { params(reach: Reach, node: Node).void }
      def refuse_unless_ready(reach, node)
        derived = Derivation.new(reach: reach).of(node.ref)
        state = derived.state
        return if state == State::Ready

        if state == State::Manual
          raise ManualNodeError, "#{node.ref} carries the `#{Node::MANUAL_LABEL}` label — a human step; close it when it is done"
        end
        # Derived with no runs, `failed` here is the label's alone.
        if state == State::Failed
          raise NotReadyError, "#{node.ref} carries the `#{Node::FAILED_LABEL}` label — `dev plan resume #{node.ref}` clears it"
        end

        detail = [derived.reason(from: node.repo), node.pull_request&.url].compact.join(": ")
        raise NotReadyError, "#{node.ref} is #{state.serialize}#{detail.empty? ? "" : " (#{detail})"} — nothing to build"
      end

      # The pass proper, in the node's worktree: stood, made runnable,
      # worked in, marked, removed.
      #
      # @param comment [GithubIssues::Comment] the ⏳ comment, edited into the outcome
      # @return [Result]
      sig { params(job: NodeJob, reach: Reach, node: Node, marks: NodeMarks, comment: GithubIssues::Comment).returns(Result) }
      def build(job, reach, node, marks, comment)
        worktree = stand_on_bases(job, reach, node)
        worktree.ensure_clean!
        make_runnable(worktree)
        brief = @ui.spin("Assembling #{node.ref}'s brief") { @assembler.assemble(reach, node, bases: worktree.base.stacked) }
        run = run_agent(job, node, brief, worktree)
        stamp = BuildStamp.new(node: node.ref, base: worktree.base.sha, model: run.model, parent_synced_at: parent_synced_at(reach, node))
        result = mark_outcome(node, marks, comment, leave_result(job, node, marks, worktree, run, stamp, comment))
        remove(worktree)
        write_summary(job, marks, stamp, result)
        @ui.note(result.line)
        result
      end

      # The ⏳ comment edited into the outcome's mark — ✅ Built with the
      # PR (and the workflow patch the pass withheld, under its marker),
      # or ✅ Closed as completed; when it could not be, the result line
      # says the mark is a comment of its own.
      #
      # @return [Result] the result, its line amended on the fallback
      sig { params(node: Node, marks: NodeMarks, comment: GithubIssues::Comment, result: Result).returns(Result) }
      def mark_outcome(node, marks, comment, result)
        url = result.pull_request_url
        text = url ? marks.built_comment(url, patch: result.workflows_patch) : marks.completed_comment
        return result if finish_mark(node, comment, text)

        Result.new(pull_request_url: url, model: result.model, line: "#{result.line}; #{MARK_APPENDED}", workflows_patch: result.workflows_patch)
      end

      # @return [NodeWorktree] the pass's worktree, stood on the bases
      sig { params(job: NodeJob, reach: Reach, node: Node).returns(NodeWorktree) }
      def stand_on_bases(job, reach, node)
        bases = job.bases || bases_of(reach, node)
        default_branch = @ui.spin("Reading #{node.repo}'s default branch") { @issues.default_branch(node.repo) }
        path = @checkout.worktree_path(node.ref.number)
        @ui.note("replacing the worktree a previous pass left at #{path}.") if path.exist?
        worktree = @ui.spin("Adding worktree #{path} on #{bases.empty? ? default_branch : bases.join(", ")} as #{node.branch}") do
          @checkout.prepare(number: node.ref.number, branch: node.branch, bases: bases, default_branch: default_branch)
        end
        worktree.base.gone.each { |gone| @ui.note("base #{gone} is no longer on origin — merged; standing on #{default_branch} instead.") }
        worktree
      end

      # `dev up` in the worktree, so the checks the brief asks for can run
      # there; a tree without a dev.yml has nothing to set up.
      #
      # @return [void]
      # @raise [WorktreeToolchain::SetupFailedError] the pass refuses before the agent starts
      sig { params(worktree: NodeWorktree).void }
      def make_runnable(worktree)
        ran = @ui.step("dev up in #{worktree.path}") { @toolchain.install(worktree.path) }
        @ui.note("#{worktree.path} has no #{WorktreeToolchain::PROJECT_FILE} — nothing to set up.") unless ran
      end

      # The worktree, the build containers `up` stood on it and its local
      # branch go once the mark is on GitHub; a removal git refuses is
      # noted, never a failure of a pass that already left its PR or
      # closure.
      #
      # @return [void]
      sig { params(worktree: NodeWorktree).void }
      def remove(worktree)
        @ui.spin("Removing worktree #{worktree.path}") do
          @toolchain.uninstall(worktree.path)
          @checkout.remove(worktree)
        end
      rescue Dev::Lifecycle::Git::CommandFailedError => e
        @ui.note("{{x}} could not remove the worktree at #{worktree.path}: #{e.message}")
      end

      # @return [Pathname, nil] the worktree a failed pass leaves, when it exists
      sig { params(node: Node).returns(T.nilable(Pathname)) }
      def kept_worktree(node)
        path = @checkout.worktree_path(node.ref.number)
        path.directory? ? path : nil
      rescue Dev::Lifecycle::Git::CommandFailedError
        # The checkout could not even say where its common dir is: the
        # failure being marked is that, and there is no tree to name.
        nil
      end

      # A `--local` pass derives its bases as the driver would: the
      # blockers' open PR heads, in edge order.
      #
      # @return [Array<String>]
      sig { params(reach: Reach, node: Node).returns(T::Array[String]) }
      def bases_of(reach, node)
        node.blocked_by.filter_map do |blocker|
          pull_request = reach.include?(blocker) ? reach.node(blocker).pull_request : nil
          pull_request.head if pull_request && !pull_request.merged?
        end
      end

      # @return [Dev::Agent::RunResult]
      # @raise [AgentStoppedError]
      sig { params(job: NodeJob, node: Node, brief: Brief, worktree: NodeWorktree).returns(Dev::Agent::RunResult) }
      def run_agent(job, node, brief, worktree)
        run = @ui.step("Agent pass on #{node.ref} in #{worktree.path}") do
          @agent.run_prompt(
            brief.render, cwd: worktree.path.to_s, model: job.model, force: true, caller_model: node.body.model, verb: VERB,
            out: @err, err: @err,
          )
        end
        raise AgentStoppedError, "the agent stopped without completing (#{run.stop_reason})" unless run.completed?

        run
      end

      # The terminal mark, by the pass's two ends (dev#1244): a PR when
      # the agent changed the tree; a completed closure under the agent's
      # reason when it changed nothing and ended its message on a
      # `Complete:` line; neither is the failure the rescue arm marks.
      #
      # @param comment [GithubIssues::Comment] the pass's ⏳ comment, where a workflow patch will sit
      # @return [Result]
      # @raise [NoOutcomeError] no staged change and no completion
      sig do
        params(
          job: NodeJob, node: Node, marks: NodeMarks, worktree: NodeWorktree, run: Dev::Agent::RunResult, stamp: BuildStamp,
          comment: GithubIssues::Comment,
        ).returns(Result)
      end
      def leave_result(job, node, marks, worktree, run, stamp, comment)
        return open_pull_request(job, node, marks, worktree, run, stamp, comment) if worktree.stage_changes

        completion = Completion.in_message(run.text)
        raise NoOutcomeError, NO_OUTCOME if completion.nil?

        close_completed(node, marks, run, completion)
      end

      # The first end: the branch pushed and its PR opened.
      #
      # @return [Result]
      sig do
        params(
          job: NodeJob, node: Node, marks: NodeMarks, worktree: NodeWorktree, run: Dev::Agent::RunResult, stamp: BuildStamp,
          comment: GithubIssues::Comment,
        ).returns(Result)
      end
      def open_pull_request(job, node, marks, worktree, run, stamp, comment)
        patch = withhold_workflows(job, worktree)
        url = @ui.spin("Pushing #{node.branch} and opening its PR") { publish(job, node, marks, worktree, stamp, comment, patch) }
        line = "{{v}} opened #{url} — model #{model_label(run)}, #{run.usage_label}"
        line = "#{line}; 🧩 workflow patch awaits `dev plan apply-workflows #{url}`" if patch
        Result.new(pull_request_url: url, model: run.model, line: line, workflows_patch: patch)
      end

      # The second end: the agent's reason as a ➖ comment, then the node
      # closed as completed — the claim the agent made, recorded where a
      # person reads it.
      #
      # @return [Result]
      sig { params(node: Node, marks: NodeMarks, run: Dev::Agent::RunResult, completion: Completion).returns(Result) }
      def close_completed(node, marks, run, completion)
        @ui.spin("Closing #{node.ref} as completed") do
          @issues.comment(node.ref, marks.completion_comment(completion.reason))
          @issues.close_completed(node.ref)
        end
        Result.new(
          pull_request_url: nil, model: run.model,
          line: "{{v}} closed #{node.ref} as completed — #{completion.reason}; model #{model_label(run)}, #{run.usage_label}",
        )
      end

      # Under the App identity, the staged changes under `.github/workflows`
      # leave the index for the built comment (dev#1181); the patch goes to
      # the job log too — the one place a patch too large for a comment
      # can be read from. A `--local` pass withholds nothing.
      #
      # @return [WorkflowsPatch, nil] the patch withheld
      sig { params(job: NodeJob, worktree: NodeWorktree).returns(T.nilable(WorkflowsPatch)) }
      def withhold_workflows(job, worktree)
        return nil unless job.app_identity?

        diff = worktree.withhold_workflows
        return nil if diff.nil?

        patch = WorkflowsPatch.new(diff: diff)
        @ui.note("🧩 withholding #{patch.files.join(", ")} from the commit — the App identity cannot push workflows; the patch rides the built comment.")
        @err.puts("--- workflow patch withheld from the commit ---", patch.diff, "--- end of workflow patch ---")
        patch
      end

      # Commit, push, open the PR (or refresh the one a previous pass left
      # on the branch), label it when a workflow patch waits, request the
      # requester's review.
      #
      # @param comment [GithubIssues::Comment] the pass's comment, where the patch will sit
      # @param patch [WorkflowsPatch, nil] the workflow diff withheld from the commit
      # @return [String] the PR's URL
      sig do
        params(
          job: NodeJob, node: Node, marks: NodeMarks, worktree: NodeWorktree, stamp: BuildStamp, comment: GithubIssues::Comment,
          patch: T.nilable(WorkflowsPatch),
        ).returns(String)
      end
      def publish(job, node, marks, worktree, stamp, comment, patch)
        # A pass whose every change was withheld still commits, empty: the
        # PR is what carries the label and the patch's claim on the node.
        worktree.commit("#{format(COMMIT_SUBJECT, title: node.title)}\n\nRequested by @#{job.requester}", allow_empty: !patch.nil?)
        worktree.push
        body = marks.pull_request_body(stamp, patch_comment_url: patch && comment.url)
        existing = @pull_requests.find_open(node.repo, head: node.branch)
        detail = if existing
          @pull_requests.update_body(node.repo, existing.number, body: body)
          existing
        else
          @pull_requests.open(node.repo, head: node.branch, base: pull_request_base(worktree), title: marks.pull_request_title, body: body)
        end
        label_patch(node, detail, patch, refreshed: !existing.nil?)
        request_review(node, detail, job.requester)
        detail.html_url
      end

      # The PR's base as origin has it now — the default branch when the
      # base merged while the agent worked, said so.
      #
      # @return [String]
      sig { params(worktree: NodeWorktree).returns(String) }
      def pull_request_base(worktree)
        base = worktree.pull_request_base
        if base != worktree.base.branch
          @ui.note("base #{worktree.base.branch} is no longer on origin — merged while the pass ran; the PR opens on #{base} instead.")
        end
        base
      end

      # `workflows-patch` on the PR while a patch waits; off a refreshed PR
      # whose new head withheld none — this pass's sweep replaced the one
      # the label was for. Either write is judged by the labels read back.
      #
      # @param detail [GithubPullRequests::Detail] the PR
      # @param patch [WorkflowsPatch, nil]
      # @param refreshed [Boolean] whether the PR predates this pass
      # @return [void]
      # @raise [LabelError] the label did not read back as written
      sig { params(node: Node, detail: GithubPullRequests::Detail, patch: T.nilable(WorkflowsPatch), refreshed: T::Boolean).void }
      def label_patch(node, detail, patch, refreshed:)
        label = PullRequest::WORKFLOWS_PATCH_LABEL
        ref = IssueRef.new(owner_repo: node.repo, number: detail.number)
        if patch
          after = @issues.add_labels(ref, [label])
          raise LabelError, "#{detail.html_url} does not carry `#{label}` after the write" unless after.include?(label)
        elsif refreshed && @issues.labels(ref).include?(label)
          after = @issues.remove_label(ref, label)
          raise LabelError, "#{detail.html_url} still carries `#{label}` after the write" if after.include?(label)
        end
      end

      # `failed` off the node as the pass starts, when a previous pass
      # left it there: a node running again never reads failed. Judged by
      # the labels read back.
      #
      # @return [void]
      # @raise [LabelError] the label is still on the node after the write
      sig { params(node: Node).void }
      def clear_failed(node)
        label = Node::FAILED_LABEL
        return unless @issues.labels(node.ref).include?(label)

        after = @issues.remove_label(node.ref, label)
        raise LabelError, "#{node.ref} still carries `#{label}` after the write" if after.include?(label)
      end

      # `failed` on the node beside its ❌ comment: the mark every surface
      # reads the failure from, lifted by `dev plan resume`. Judged by the
      # labels read back.
      #
      # @return [void]
      # @raise [LabelError] the label is not on the node after the write
      sig { params(node: Node).void }
      def mark_failed(node)
        label = Node::FAILED_LABEL
        after = @issues.add_labels(node.ref, [label])
        raise LabelError, "#{node.ref} does not carry `#{label}` after the write" unless after.include?(label)
      end

      # A review request GitHub refuses (the requester is the PR's author,
      # or cannot review here) is noted, not fatal: the PR is the mark.
      #
      # @return [void]
      sig { params(node: Node, detail: GithubPullRequests::Detail, requester: String).void }
      def request_review(node, detail, requester)
        @pull_requests.request_reviewers(node.repo, detail.number, logins: [requester])
      rescue GithubPullRequests::Error => e
        @ui.note("{{x}} could not request @#{requester}'s review on #{detail.html_url}: #{e.message}")
      end

      # @return [String, nil] the parent body's `synced_at` the pass read
      sig { params(reach: Reach, node: Node).returns(T.nilable(String)) }
      def parent_synced_at(reach, node)
        parent = node.parent
        parent && reach.include?(parent) ? reach.node(parent).updated_at : nil
      end

      # @return [void]
      sig { params(job: NodeJob, marks: NodeMarks, stamp: BuildStamp, result: Result).void }
      def write_summary(job, marks, stamp, result)
        path = job.summary_path
        return if path.nil?

        path.open("a") { |file| file.write(marks.job_summary(stamp, result: result.line.delete_prefix("{{v}} "))) }
      end

      # Edit the pass's comment into its terminal mark. A comment that
      # cannot be edited — deleted meanwhile, a 404 — gets the mark
      # appended as a comment of its own, so the node never goes without
      # one; neither write's failure is the pass's.
      #
      # @param comment [GithubIssues::Comment] the ⏳ comment
      # @param text [String] the terminal mark
      # @return [Boolean] whether the ⏳ comment now carries the mark
      sig { params(node: Node, comment: GithubIssues::Comment, text: String).returns(T::Boolean) }
      def finish_mark(node, comment, text)
        @issues.edit_comment(node.ref, comment.id, text)
        true
      rescue GithubIssues::Error => e
        @ui.note("{{x}} could not edit the ⏳ comment on #{node.ref} (#{e.message}) — leaving the mark as a new comment.")
        leave_mark(node, text)
        false
      end

      # A mark as a comment of its own, whose failure must not hide the
      # pass's.
      #
      # @return [void]
      sig { params(node: Node, text: String).void }
      def leave_mark(node, text)
        @issues.comment(node.ref, text)
      rescue GithubIssues::Error => e
        @ui.note("{{x}} could not leave the mark on #{node.ref}: #{e.message}")
      end

      sig { params(run: Dev::Agent::RunResult).returns(String) }
      def model_label(run)
        run.model || "unreported by the provider"
      end
    end
  end
end
