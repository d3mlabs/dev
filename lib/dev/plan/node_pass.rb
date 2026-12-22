# typed: strict
# frozen_string_literal: true

require "stringio"
require_relative "../agent/accessor"
require_relative "../ui"
require_relative "brief_assembler"
require_relative "build_stamp"
require_relative "derivation"
require_relative "github_issues"
require_relative "github_pull_requests"
require_relative "graph_reader"
require_relative "node"
require_relative "node_checkout"
require_relative "node_job"
require_relative "node_marks"
require_relative "provenance"
require_relative "reach"
require_relative "state"
require_relative "store"

module Dev
  module Plan
    # One node's agent pass (plans#104, *what a node job receives*, *every
    # node outcome leaves a durable mark*): read the plan's reach, refuse
    # a node that is not ready, mark the node as building, then — under the
    # checkout's lock — stand the checkout on the node's bases, hand the
    # agent the brief, and leave exactly one terminal mark: a PR on the
    # node's branch with the requester as reviewer, a closure as not
    # planned with the agent's account, or a ❌/🔒 comment with the reason.
    #
    # The start comment is never edited and nothing here is ever read
    # back: state derives from the run, the PR and the closure.
    class NodePass
      extend T::Sig

      # The node carries the `manual` label: a human step, never built.
      class ManualNodeError < RuntimeError; end

      # The node is not ready — built, done, blocked, held — so the pass
      # would be a second one or a premature one.
      class NotReadyError < RuntimeError; end

      # The node is not a node of the plan given.
      class NotANodeError < RuntimeError; end

      # The agent's turn ended other than by completing (a refusal, a
      # cancelled turn): no result to judge.
      class AgentStoppedError < RuntimeError; end

      # The verb the project's `agent: models:` is read for.
      VERB = "build-node"
      COMMIT_SUBJECT = "dev plan build-node: %<title>s"

      # What the pass left.
      class Result < T::Struct
        # @return [String, nil] the PR's URL; nil for a closure
        const :pull_request_url, T.nilable(String)
        # @return [String, nil] the resolved model id
        const :model, T.nilable(String)
        # @return [String] the result line as noted
        const :line, String
      end

      # @param ui [Dev::Ui]
      # @param graph_reader [GraphReader] where the plan's reach is read
      # @param store [Store] where ancestors beyond the reach are read
      # @param issues [GithubIssues] the node's comments and closure
      # @param pull_requests [GithubPullRequests] the PR and the blockers' PRs
      # @param provenance [Provenance] the gate on bodies entering the brief by edge
      # @param checkout [NodeCheckout] the git half, over the checkout the agent works in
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
          agent: Dev::Agent::Accessor,
          err: T.any(IO, StringIO),
        ).void
      end
      def initialize(ui:, graph_reader:, store:, issues:, pull_requests:, provenance:, checkout:, agent:, err: $stderr)
        @ui = ui
        @graph_reader = graph_reader
        @issues = issues
        @pull_requests = pull_requests
        @checkout = checkout
        @agent = agent
        @err = err
        @assembler = T.let(BriefAssembler.new(store: store, pull_requests: pull_requests, provenance: provenance), BriefAssembler)
      end

      # @param job [NodeJob] the job's facts
      # @return [Result]
      # @raise [ManualNodeError, NotReadyError, NotANodeError] a preflight refusal, before any mark
      # @raise [NodeCheckout::BusyError] another pass holds the checkout (the 🔒 mark left)
      # @raise [StandardError] anything after the start comment, re-raised once the ❌ mark is left
      sig { params(job: NodeJob).returns(Result) }
      def call(job)
        reach = @ui.spin("Reading #{job.plan}'s reach off GitHub") { @graph_reader.reach(job.plan) }
        node = node_of(reach, job)
        refuse_unless_ready(reach, node)
        marks = NodeMarks.new(job: job, node: node)
        @ui.spin("Marking #{node.ref} as building") { @issues.comment(node.ref, marks.start_comment) }
        begin
          @checkout.with_lock { build(job, reach, node, marks) }
        rescue NodeCheckout::BusyError => e
          leave_mark(node, marks.busy_comment(e.message))
          raise
        rescue StandardError => e
          leave_mark(node, marks.failed_comment(e.message))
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

        detail = [derived.reason(from: node.repo), node.pull_request&.url].compact.join(": ")
        raise NotReadyError, "#{node.ref} is #{state.serialize}#{detail.empty? ? "" : " (#{detail})"} — nothing to build"
      end

      # The pass proper, under the lock.
      #
      # @return [Result]
      sig { params(job: NodeJob, reach: Reach, node: Node, marks: NodeMarks).returns(Result) }
      def build(job, reach, node, marks)
        @checkout.ensure_clean!
        previous = @checkout.current_ref
        begin
          base = stand_on_bases(job, reach, node)
          brief = @ui.spin("Assembling #{node.ref}'s brief") { @assembler.assemble(reach, node, bases: base.stacked) }
          run = run_agent(job, node, brief)
          stamp = BuildStamp.new(node: node.ref, base: base.sha, model: run.model, parent_synced_at: parent_synced_at(reach, node))
          result = leave_result(job, node, marks, base, run, stamp)
          write_summary(job, marks, stamp, result)
          @ui.note(result.line)
          result
        ensure
          @ui.note("#{@checkout.root} left on #{node.branch} — its tree is not clean.") unless @checkout.restore(previous)
        end
      end

      # @return [NodeCheckout::Base]
      sig { params(job: NodeJob, reach: Reach, node: Node).returns(NodeCheckout::Base) }
      def stand_on_bases(job, reach, node)
        bases = job.bases || bases_of(reach, node)
        default_branch = @ui.spin("Reading #{node.repo}'s default branch") { @issues.default_branch(node.repo) }
        base = @ui.spin("Standing #{@checkout.root} on #{bases.empty? ? default_branch : bases.join(", ")} as #{node.branch}") do
          @checkout.prepare(branch: node.branch, bases: bases, default_branch: default_branch)
        end
        base.gone.each { |gone| @ui.note("base #{gone} is no longer on origin — merged; standing on #{default_branch} instead.") }
        base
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
      sig { params(job: NodeJob, node: Node, brief: Brief).returns(Dev::Agent::RunResult) }
      def run_agent(job, node, brief)
        run = @ui.step("Agent pass on #{node.ref}") do
          @agent.run_prompt(
            brief.render, cwd: @checkout.root.to_s, model: job.model, force: true, caller_model: node.body.model, verb: VERB,
            out: @err, err: @err,
          )
        end
        raise AgentStoppedError, "the agent stopped without completing (#{run.stop_reason})" unless run.completed?

        run
      end

      # The terminal mark: a PR when the agent changed the tree, the
      # closure otherwise.
      #
      # @return [Result]
      sig do
        params(
          job: NodeJob, node: Node, marks: NodeMarks, base: NodeCheckout::Base, run: Dev::Agent::RunResult, stamp: BuildStamp,
        ).returns(Result)
      end
      def leave_result(job, node, marks, base, run, stamp)
        outcome = run.usage_label
        if @checkout.stage_changes
          url = @ui.spin("Pushing #{node.branch} and opening its PR") { publish(job, node, marks, base, stamp) }
          Result.new(pull_request_url: url, model: run.model, line: "{{v}} opened #{url} — model #{model_label(run)}, #{outcome}")
        else
          @ui.spin("Closing #{node.ref} as not planned") do
            @issues.comment(node.ref, marks.no_changes_comment(run.text))
            @issues.close_not_planned(node.ref)
          end
          Result.new(
            pull_request_url: nil, model: run.model,
            line: "{{v}} closed #{node.ref} as not planned — no changes; model #{model_label(run)}, #{outcome}",
          )
        end
      end

      # Commit, push, open the PR (or refresh the one a previous pass left
      # on the branch), request the requester's review.
      #
      # @return [String] the PR's URL
      sig do
        params(job: NodeJob, node: Node, marks: NodeMarks, base: NodeCheckout::Base, stamp: BuildStamp).returns(String)
      end
      def publish(job, node, marks, base, stamp)
        @checkout.commit("#{format(COMMIT_SUBJECT, title: node.title)}\n\nRequested by @#{job.requester}")
        @checkout.push(node.branch)
        body = marks.pull_request_body(stamp)
        existing = @pull_requests.find_open(node.repo, head: node.branch)
        detail = if existing
          @pull_requests.update_body(node.repo, existing.number, body: body)
          existing
        else
          @pull_requests.open(node.repo, head: node.branch, base: base.branch, title: marks.pull_request_title, body: body)
        end
        request_review(node, detail, job.requester)
        detail.html_url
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

      # The terminal comment, whose own failure must not hide the pass's.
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
