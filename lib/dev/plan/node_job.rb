# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../actions_job_context"
require_relative "dispatch"
require_relative "dispatch_workflow"
require_relative "issue_ref"

module Dev
  module Plan
    # The facts a node's pass has about the job it runs in: what the driver
    # dispatched (the bases, the requester, the dispatch id, the model, the
    # driver's run) and what the runner says of this run (its URL, the job
    # summary file). Read once from the environment the stub's verbs step
    # sets — or minted for a `--local` pass, where the operator is the
    # requester, the id is fresh and there is no run.
    class NodeJob < T::Struct
      extend T::Sig

      # The stub set the job up without a requester or a dispatch id: the
      # pass cannot attribute or name itself.
      class IncompleteDispatchError < RuntimeError; end

      SERVER_URL_ENV = "GITHUB_SERVER_URL"
      STEP_SUMMARY_ENV = "GITHUB_STEP_SUMMARY"
      DEFAULT_SERVER_URL = "https://github.com"

      const :plan, IssueRef
      const :node, IssueRef
      # The base refs the checkout stands on; nil leaves the pass to derive
      # them from the blockers' open PRs (a `--local` pass).
      const :bases, T.nilable(T::Array[String])
      const :requester, String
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

      class << self
        extend T::Sig

        # The job as the stub set it up: the dispatch inputs under their
        # `DEV_PLAN_*` names, the run from GitHub's own variables.
        #
        # @param plan [IssueRef]
        # @param node [IssueRef]
        # @param model [String, nil] `--model` on the verb; over the input
        # @param env [Hash{String => String, nil}]
        # @return [NodeJob]
        # @raise [IncompleteDispatchError] a requester or dispatch id the stub never set
        sig { params(plan: IssueRef, node: IssueRef, model: T.nilable(String), env: T::Hash[String, T.nilable(String)]).returns(NodeJob) }
        def from_environment(plan:, node:, model: nil, env: ENV.to_h)
          new(
            plan: plan,
            node: node,
            bases: env.fetch(DispatchWorkflow::BASES_ENV, "").to_s.split(Dispatch::BASES_SEPARATOR).map(&:strip).reject(&:empty?),
            requester: required(env, DispatchWorkflow::REQUESTER_ENV),
            dispatch_id: required(env, DispatchWorkflow::DISPATCH_ID_ENV),
            model: model || presence(env[DispatchWorkflow::MODEL_ENV]),
            driver_run: presence(env[DispatchWorkflow::DRIVER_RUN_ENV]),
            run_url: run_url_of(env),
            summary_path: presence(env[STEP_SUMMARY_ENV])&.then { |path| Pathname(path) },
          )
        end

        # A `--local` pass: no driver, so the operator is the requester and
        # the id is minted here.
        #
        # @param plan [IssueRef]
        # @param node [IssueRef]
        # @param requester [String] the operator's login
        # @param model [String, nil] `--model`
        # @param dispatch_id [String] (injectable for tests)
        # @return [NodeJob]
        sig { params(plan: IssueRef, node: IssueRef, requester: String, model: T.nilable(String), dispatch_id: String).returns(NodeJob) }
        def local(plan:, node:, requester:, model: nil, dispatch_id: Dispatch.mint_id)
          new(
            plan: plan, node: node, bases: nil, requester: requester, dispatch_id: dispatch_id, model: model,
            driver_run: nil, run_url: nil, summary_path: nil,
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
            "#{key} is not set — the plan workflow stub sets it from the dispatch inputs; outside a job, run with --local",
          )
        end

        # @param value [String, nil]
        # @return [String, nil] the value, nil when blank
        sig { params(value: T.nilable(String)).returns(T.nilable(String)) }
        def presence(value)
          value.nil? || value.strip.empty? ? nil : value.strip
        end

        # `GITHUB_SERVER_URL/GITHUB_REPOSITORY/actions/runs/GITHUB_RUN_ID`.
        #
        # @param env [Hash]
        # @return [String, nil] nil outside a job
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(T.nilable(String)) }
        def run_url_of(env)
          job = Dev::ActionsJobContext.job(env.compact)
          return nil if job.nil?

          "#{env.fetch(SERVER_URL_ENV, DEFAULT_SERVER_URL)}/#{job.repository}/actions/runs/#{job.run_id}"
        end
      end

      # @return [Boolean] whether the pass runs outside a job
      sig { returns(T::Boolean) }
      def local?
        run_url.nil?
      end

      # The driver's command as run, reconstructed from the inputs — the
      # start comment's second line. The model rides as `--model`, since a
      # driver that took one passed it down.
      #
      # @return [String]
      sig { returns(String) }
      def driver_command
        ["dev plan build #{plan.number}", model && "--model #{model}"].compact.join(" ")
      end
    end
  end
end
