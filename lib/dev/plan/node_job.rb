# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../actions_job_context"
require_relative "dispatch"
require_relative "dispatch_workflow"
require_relative "driver_identity"
require_relative "issue_ref"
require_relative "requester"

module Dev
  module Plan
    # The facts a node's pass has about the job it runs in: what the driver
    # dispatched (the bases, the requester, the identity it drove as, the
    # dispatch id, the model, the driver's run) and what the runner says of
    # this run (its URL, the job summary file). Read once from the
    # environment the stub's verbs step sets — or minted for a `--local`
    # pass, where the operator is the requester, the id is fresh and there
    # is no run.
    class NodeJob < T::Struct
      extend T::Sig

      # The stub set the job up without a requester, a driver or a dispatch
      # id: the pass cannot attribute or name itself.
      class IncompleteDispatchError < RuntimeError; end

      STEP_SUMMARY_ENV = "GITHUB_STEP_SUMMARY"

      const :plan, IssueRef
      const :node, IssueRef
      # The base refs the checkout stands on; nil leaves the pass to derive
      # them from the blockers' open PRs (a `--local` pass).
      const :bases, T.nilable(T::Array[String])
      # Who the pass is for (dev#1298): the dispatch's `requester` input as
      # the driver derived it — the PR's `Requested by` line and, the
      # machine users among them left out, its reviewers.
      const :requester, Requester
      # The identity the driver drove as when it started this pass
      # (plans#139) — the dispatch's `driver` input, or the operator's own
      # for a `--local` pass; recorded in the mark beside the requester.
      const :driver, DriverIdentity
      const :dispatch_id, String
      # The model from `--model` (the dispatch input, or the flag); nil
      # leaves the node's own, then the verb's.
      const :model, T.nilable(String)
      # The driver's run URL; nil for a laptop driver or a local pass.
      const :driver_run, T.nilable(String)
      # This run's URL; nil outside a job.
      const :run_url, T.nilable(String)
      # Where the job summary is appended; nil outside a job.
      const :summary_path, T.nilable(Pathname)
      # The ref the driver was given, as the operator typed it (`dev#1078`,
      # `plans#104`, `1078`) — what the start comment's driver line names;
      # nil for a dispatched job, whose line is rendered from the plan.
      const :driver_ref, T.nilable(String), default: nil
      # Whether the pass reworks the node's existing PR — its branch
      # rebased onto the base, then the fix loop, then a push to the same
      # branch (dev#1333) — instead of building it afresh.
      const :rework, T::Boolean, default: false

      class << self
        extend T::Sig

        # The job as the stub set it up: the dispatch inputs under their
        # `DEV_PLAN_*` names, the run from GitHub's own variables.
        #
        # @param plan [IssueRef]
        # @param node [IssueRef]
        # @param model [String, nil] `--model` on the verb; over the input
        # @param rework [Boolean] `--rework` on the verb
        # @param env [Hash{String => String, nil}]
        # @return [NodeJob]
        # @raise [IncompleteDispatchError] a requester, driver or dispatch id the stub never set
        # @raise [DriverIdentity::NotAssignableError] a driver that is a bot's login
        sig do
          params(
            plan: IssueRef, node: IssueRef, model: T.nilable(String), rework: T::Boolean, env: T::Hash[String, T.nilable(String)],
          ).returns(NodeJob)
        end
        def from_environment(plan:, node:, model: nil, rework: false, env: ENV.to_h)
          new(
            plan: plan,
            node: node,
            bases: env.fetch(DispatchWorkflow::BASES_ENV, "").to_s.split(Dispatch::BASES_SEPARATOR).map(&:strip).reject(&:empty?),
            requester: Requester.parse(required(env, DispatchWorkflow::REQUESTER_ENV)),
            driver: DriverIdentity.new(login: required(env, DispatchWorkflow::DISPATCH_DRIVER_ENV)),
            dispatch_id: required(env, DispatchWorkflow::DISPATCH_ID_ENV),
            model: model || presence(env[DispatchWorkflow::MODEL_ENV]),
            driver_run: presence(env[DispatchWorkflow::DRIVER_RUN_ENV]),
            run_url: Dev::ActionsJobContext.run_url(env.compact),
            summary_path: presence(env[STEP_SUMMARY_ENV])&.then { |path| Pathname(path) },
            rework: rework,
          )
        end

        # A `--local` pass: no driver process, so the operator is the
        # requester and drives as this machine's identity, the id is minted
        # here, and the ref they typed is what the start comment names.
        #
        # @param plan [IssueRef]
        # @param node [IssueRef]
        # @param requester [Requester] the operator, by the token's login
        # @param driver [DriverIdentity] the identity this machine drives as
        # @param driver_ref [String] the ref as typed
        # @param model [String, nil] `--model`
        # @param rework [Boolean] `--rework`
        # @param dispatch_id [String] (injectable for tests)
        # @return [NodeJob]
        sig do
          params(
            plan: IssueRef, node: IssueRef, requester: Requester, driver: DriverIdentity, driver_ref: String, model: T.nilable(String),
            rework: T::Boolean, dispatch_id: String,
          ).returns(NodeJob)
        end
        def local(plan:, node:, requester:, driver:, driver_ref:, model: nil, rework: false, dispatch_id: Dispatch.mint_id)
          new(
            plan: plan, node: node, bases: nil, requester: requester, driver: driver, dispatch_id: dispatch_id, model: model,
            driver_run: nil, run_url: nil, summary_path: nil, driver_ref: driver_ref, rework: rework,
          )
        end

        private

        # @param env [Hash]
        # @param key [String]
        # @return [String]
        # @raise [IncompleteDispatchError]
        sig { params(env: T::Hash[String, T.nilable(String)], key: String).returns(String) }
        def required(env, key)
          presence(env[key]) || raise(
            IncompleteDispatchError,
            "#{key} is not set — the plan workflow stub sets it from the dispatch inputs (`dev plan init` refreshes a stub from before " \
              "the input); outside a job, run with --local",
          )
        end

        # @param value [String, nil]
        # @return [String, nil] the value, nil when blank
        sig { params(value: T.nilable(String)).returns(T.nilable(String)) }
        def presence(value)
          value.nil? || value.strip.empty? ? nil : value.strip
        end
      end

      # @return [Boolean] whether the pass runs outside a job
      sig { returns(T::Boolean) }
      def local?
        run_url.nil?
      end

      # Whether the pass pushes as the App: a job's identity step minted
      # its `GH_TOKEN`, and the App holds no `workflows` permission, so a
      # push touching `.github/workflows/**` is refused (dev#1181). A
      # `--local` pass pushes as the operator, who may.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def app_identity?
        !local?
      end

      # The driver's command as run — the start comment's second line: the
      # ref as the operator typed it with `--local` for a local job, the
      # plan's number reconstructed from the inputs for a dispatched one.
      # The model rides as `--model`, since a driver that took one passed
      # it down; a rework names `--rework`.
      #
      # @return [String] `dev plan build <ref> [--local] [--model <id>] [--rework]`
      sig { returns(String) }
      def driver_command
        typed = driver_ref
        [
          "dev plan build #{typed || plan.number}",
          ("--local" if typed),
          ("--model #{model}" if model),
          ("--rework" if rework),
        ].compact.join(" ")
      end
    end
  end
end
