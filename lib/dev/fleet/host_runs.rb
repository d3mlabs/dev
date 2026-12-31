# typed: strict
# frozen_string_literal: true

require "securerandom"
require "dev/lifecycle/workflow_run"
require "dev/lifecycle/workflow_runs"
require "dev/plan/dispatch"
require "dev/runner_registry"
require "dev/value_equality"
require_relative "deploy_workflow"
require_relative "host_name"
require_relative "management"
require_relative "wait_window"

module Dev
  module Fleet
    # The fleet's hands at GitHub, one run per host (dev#1084): whether a
    # host has joined — its management slot is enrolled at the fleet
    # repo, labelled `fleet` and `host-<name>`, online or off — one
    # dispatch of the fleet repo's `dev-fleet.yml` for a host that has,
    # the run found by the name the stub gives it, the runs watched for
    # a window, and a completed run's frame read back from its log. The
    # verb's one GitHub boundary for the hosts; the groups are
    # GroupDeployer's.
    #
    # A dispatch is one `workflow_dispatch`, which answers no run id: the
    # run is located by the name the stub computes from the inputs (the
    # `dev plan` pattern), the dispatch id making the name unique.
    class HostRuns
      extend T::Sig

      # One host's run as this deploy made it: the host, the run as last
      # read, and when the dispatch was made — what "pending since" is
      # read from before the forge has started the run.
      class Dispatched < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :host, HostName
        const :run, Lifecycle::WorkflowRun
        const :dispatched_at, Time

        # @param run [Lifecycle::WorkflowRun] the run as re-read
        # @return [Dispatched] the same dispatch, the run refreshed
        sig { params(run: Lifecycle::WorkflowRun).returns(Dispatched) }
        def with(run)
          Dispatched.new(host:, run:, dispatched_at:)
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [host, run, dispatched_at]
        end
      end

      # How long between two readings of the runs under a watch.
      POLL_INTERVAL_SECONDS = 15

      Clock = T.type_alias { T.proc.returns(Time) }
      Nonce = T.type_alias { T.proc.returns(String) }

      # The seams as production takes them — the wall clock, a random
      # nonce, Kernel#sleep — each the one definition the constructor
      # defaults to, so a test injecting a recorder replaces one thing.
      DEFAULT_CLOCK = T.let(-> { Time.now }, Clock)
      DEFAULT_NONCE = T.let(-> { SecureRandom.hex(Dev::Plan::Dispatch::ID_NONCE_BYTES) }, Nonce)
      DEFAULT_SLEEPER = T.let(->(seconds) { Kernel.sleep(seconds) }, Lifecycle::WorkflowRuns::Sleeper)

      # @param registry [Dev::RunnerRegistry] the fleet repo's runners
      # @param runs [Lifecycle::WorkflowRuns] dispatch, locate, view and log, at the fleet repo
      # @param clock [Proc] now (injectable for tests)
      # @param nonce [Proc] a fresh dispatch nonce (injectable for tests)
      # @param sleeper [Proc] how a watch waits between readings (injectable for tests)
      sig do
        params(
          registry: RunnerRegistry, runs: Lifecycle::WorkflowRuns, clock: Clock, nonce: Nonce, sleeper: Lifecycle::WorkflowRuns::Sleeper,
        ).void
      end
      def initialize(registry:, runs:, clock: DEFAULT_CLOCK, nonce: DEFAULT_NONCE, sleeper: DEFAULT_SLEEPER)
        @registry = registry
        @runs = runs
        @clock = clock
        @nonce = nonce
        @sleeper = sleeper
      end

      # Whether the host has joined the fleet: a runner at the fleet repo
      # carries `host-<name>` and `fleet` — the management slot, online or
      # offline (an offline slot is a host that is off, and a job queued
      # for it runs when it is on; no slot is a host that never joined).
      #
      # @param fleet [String] the fleet repo, `owner/repo`
      # @param host [HostName]
      # @return [Boolean]
      # @raise [Dev::RunnerRegistry::QueryError] the fleet repo's runners could not be read
      sig { params(fleet: String, host: HostName).returns(T::Boolean) }
      def joined?(fleet:, host:)
        @registry.carrying(scope: fleet, label: host.label).any? { |runner| runner.carries?(Management::LABEL) }
      end

      # Dispatch the fleet workflow for one host and find its run.
      #
      # @param fleet [String] the fleet repo, `owner/repo`
      # @param host [HostName]
      # @param generation [String] the plan's version
      # @param verb [String] DeployWorkflow::PLAN_VERB or APPLY_VERB
      # @param asset [String] the plan archive's name on the release
      # @return [Dispatched]
      # @raise [Lifecycle::Gh::CommandFailedError] the forge refused the dispatch (no such workflow, no permission)
      # @raise [Lifecycle::WorkflowRuns::RunNotListedError] the run did not appear
      sig { params(fleet: String, host: HostName, generation: String, verb: String, asset: String).returns(Dispatched) }
      def dispatch(fleet:, host:, generation:, verb:, asset:)
        now = @clock.call
        id = Dev::Plan::Dispatch.mint_id(now:, nonce: @nonce.call)
        inputs = {
          DeployWorkflow::HOST_INPUT => host.to_s,
          DeployWorkflow::GENERATION_INPUT => generation,
          DeployWorkflow::VERB_INPUT => verb,
          DeployWorkflow::ASSET_INPUT => asset,
          DeployWorkflow::ID_INPUT => id,
        }
        @runs.dispatch(workflow: DeployWorkflow::FILE_NAME, inputs:, repo: fleet)
        name = DeployWorkflow.run_name(host:, generation:, verb:, id:)
        Dispatched.new(host:, run: @runs.locate_by_name(workflow: DeployWorkflow::FILE_NAME, name:, repo: fleet), dispatched_at: now)
      end

      # Watch the runs until every one has completed or the window has
      # passed, re-reading each unfinished run every POLL_INTERVAL_SECONDS;
      # a run is never cancelled from here.
      #
      # @param fleet [String] the fleet repo, `owner/repo`
      # @param dispatched [Array<Dispatched>]
      # @param window [WaitWindow]
      # @return [Array<Dispatched>] the same dispatches, each run as last read, in the order given
      # @raise [Lifecycle::Gh::CommandFailedError] a run could not be re-read
      sig { params(fleet: String, dispatched: T::Array[Dispatched], window: WaitWindow).returns(T::Array[Dispatched]) }
      def watch(fleet:, dispatched:, window:)
        deadline = @clock.call + window.seconds
        current = dispatched
        loop do
          current = current.map { |entry| entry.run.completed? ? entry : entry.with(@runs.view(entry.run, repo: fleet)) }
          break if current.all? { |entry| entry.run.completed? } || @clock.call >= deadline

          @sleeper.call(POLL_INTERVAL_SECONDS)
        end
        current
      end

      # The run as the forge holds it now.
      #
      # @param fleet [String] the fleet repo, `owner/repo`
      # @param run [Lifecycle::WorkflowRun] as recorded
      # @return [Lifecycle::WorkflowRun]
      # @raise [Lifecycle::Gh::CommandFailedError]
      sig { params(fleet: String, run: Lifecycle::WorkflowRun).returns(Lifecycle::WorkflowRun) }
      def view(fleet:, run:)
        @runs.view(run, repo: fleet)
      end

      # The host's own frame, as the verb step of a completed run printed
      # it.
      #
      # @param fleet [String] the fleet repo, `owner/repo`
      # @param run [Lifecycle::WorkflowRun] completed
      # @return [Array<String>]
      # @raise [Lifecycle::Gh::CommandFailedError] the log is not readable
      sig { params(fleet: String, run: Lifecycle::WorkflowRun).returns(T::Array[String]) }
      def frame(fleet:, run:)
        @runs.step_log(run, step: DeployWorkflow::VERB_STEP, repo: fleet)
      end
    end
  end
end
