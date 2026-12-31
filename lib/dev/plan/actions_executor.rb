# typed: strict
# frozen_string_literal: true

require_relative "../lifecycle/workflow_runs"
require_relative "dispatch"
require_relative "dispatch_workflow"
require_relative "executor"
require_relative "github_runs"
require_relative "issue_ref"
require_relative "run"

module Dev
  module Plan
    # The `Plan::Executor` that runs on GitHub Actions (plans#104's
    # default driver): `dispatch` is a `workflow_dispatch` of the plan
    # workflow stub on the node repo's default branch, the run found by
    # the name the stub computed from the inputs; `status` is each node's
    # latest run as GitHub lists it (GithubRuns, the one reading `dev plan
    # push` makes too). A dispatch is found by name before one is
    # started (plans#139): `dispatch` reads the node's runs off the
    # listing at that moment — a run named for the node and still in
    # flight is the node's run, whichever relay started it, and nothing
    # is started — so two relays of one identity converge on GitHub's
    # fact with GitHub's lifetime; the stub's concurrency group and its
    # *already underway* step are the backstop for the window between a
    # dispatch and its listing. This executor holds nothing GitHub does
    # not: a restarted driver re-derives off the listing, and two
    # drivers meeting on a node converge on whichever run GitHub started
    # first. A repo without the stub, or one this identity cannot see,
    # cannot run here; its nodes are placeholders.
    #
    # `wait` polls the listing of the runs in flight until one moves —
    # queued to in progress, or to its conclusion — or the driver's tick
    # is spent (dev#1178), and says so once when a dispatch of this
    # driver's has sat queued past the queue wait: no runner of the label
    # serves it, because the repo is not in the pool's `repos:` or the
    # body is not among the group's admitted `workflows:` — fleet facts
    # the driver can neither read nor fix, so it names both and keeps
    # waiting.
    #
    # A rework dispatch (dev#1339) is a dispatch like any other: the
    # stub's `rework` input rides it, the run carries the node's name and
    # group, and the job runs `build-node --rework` as the App — the pass
    # on the node's existing branch, pushed back under the same PR.
    class ActionsExecutor < Executor
      extend T::Sig

      # Seconds between looks at the runs in flight. A forty-leaf plan
      # polling at this pace stays far under GitHub's per-repo API budget.
      POLL_INTERVAL = 15
      # How long a dispatch of this driver's may sit queued before the
      # driver names the pool (plans#104's N minutes).
      QUEUE_WAIT = T.let(10 * 60, Integer)

      Sleeper = T.type_alias { T.proc.params(seconds: Integer).void }
      Clock = T.type_alias { T.proc.returns(Float) }

      # The wait as production takes it: Kernel#sleep — the one definition
      # the constructor defaults to, so a test injecting a recorder
      # replaces one thing.
      DEFAULT_SLEEPER = T.let(->(seconds) { Kernel.sleep(seconds) }, Sleeper)
      # Time as production reads it: monotonic seconds, immune to the wall
      # clock moving under a long wait.
      DEFAULT_CLOCK = T.let(-> { Process.clock_gettime(Process::CLOCK_MONOTONIC).to_f }, Clock)

      # One dispatch this driver made: when, so a long queue is reported once.
      class OwnDispatch < T::Struct
        const :dispatch, Dispatch
        const :at, Float
        prop :reported, T::Boolean, default: false
      end

      # @param workflow_runs [Lifecycle::WorkflowRuns] the forge's side of a dispatch, over gh
      # @param runs [GithubRuns] the plan workflow's runs as GitHub lists them
      # @param err [IO, StringIO] where the executor speaks: the queue report
      # @param poll_interval [Integer] seconds between looks while waiting
      # @param queue_wait [Integer] seconds a dispatch may sit queued before the report
      # @param sleeper [Proc] how `wait` pauses between looks — DEFAULT_SLEEPER, injectable for tests
      # @param clock [Proc] monotonic seconds — DEFAULT_CLOCK, injectable for tests
      sig do
        params(
          workflow_runs: Lifecycle::WorkflowRuns, runs: T.untyped, err: T.any(IO, StringIO), poll_interval: Integer,
          queue_wait: Integer, sleeper: Sleeper, clock: Clock,
        ).void
      end
      def initialize(workflow_runs:, runs:, err: $stderr, poll_interval: POLL_INTERVAL, queue_wait: QUEUE_WAIT,
        sleeper: DEFAULT_SLEEPER, clock: DEFAULT_CLOCK)
        super()
        @workflow_runs = workflow_runs
        @runs = runs
        @err = err
        @poll_interval = poll_interval
        @queue_wait = queue_wait
        @sleeper = sleeper
        @clock = clock
        # Every run this executor dispatched or observed, by its node.
        @known = T.let({}, T::Hash[IssueRef, Run])
        @own = T.let({}, T::Hash[IssueRef, OwnDispatch])
        @carrying = T.let({}, T::Hash[String, T::Boolean])
      end

      # The listing first: a read of GitHub at this moment, never what an
      # earlier `status` cached — a run under the node's name another
      # relay started since is the node's run.
      sig { override.params(dispatch: Dispatch).returns(Run) }
      def dispatch(dispatch)
        ref = dispatch.node
        listed = @runs.latest([ref])[ref]
        if listed&.in_flight?
          @known[ref] = listed
          return listed
        end

        @workflow_runs.dispatch(workflow: DispatchWorkflow::FILE_NAME, inputs: dispatch.inputs, repo: ref.owner_repo)
        located = @workflow_runs.locate_by_name(workflow: DispatchWorkflow::FILE_NAME, name: dispatch.run_name, repo: ref.owner_repo)
        run = Run.as_listed(status: located.status, conclusion: located.conclusion.to_s, url: located.url)
        @known[ref] = run
        @own[ref] = OwnDispatch.new(dispatch: dispatch, at: @clock.call)
        run
      end

      sig { override.params(refs: T::Array[IssueRef]).returns(T::Hash[IssueRef, Run]) }
      def status(refs)
        @known.merge!(@runs.latest(refs))
        refs.to_h { |ref| [ref, @known[ref]] }.compact
      end

      sig { override.params(owner_repo: String).returns(T::Boolean) }
      def runnable?(owner_repo)
        @carrying[owner_repo] = @workflow_runs.carries?(workflow: DispatchWorkflow::FILE_NAME, repo: owner_repo) unless @carrying.key?(owner_repo)
        @carrying.fetch(owner_repo)
      end

      sig { override.returns(T::Boolean) }
      def in_flight?
        @known.values.any?(&:in_flight?)
      end

      # Looks at the poll interval, the last one cut to what is left of
      # the timeout, so a tick shorter than the interval still returns on
      # time and a longer one is several looks. With a `woken` to ask,
      # each look's sleep is taken in slices of WAKE_SLICE, the question
      # asked after each — the forge is asked no more often for it.
      sig { override.params(timeout: Integer, woken: T.nilable(Woken)).void }
      def wait(timeout:, woken: nil)
        return unless in_flight?

        deadline = @clock.call + timeout
        loop do
          remaining = deadline - @clock.call
          return if remaining <= 0
          return if doze([@poll_interval, remaining.ceil].min, woken)
          return if refresh_in_flight

          report_unserved
        end
      end

      # A dispatched run is GitHub's: the driver stops watching it, and
      # ends nothing — a run in a job is cancelled there, not here.
      sig { override.returns(T::Array[IssueRef]) }
      def stop
        @known.clear
        []
      end

      private

      # One look's sleep: whole when nothing can wake the driver; else in
      # slices of WAKE_SLICE, `woken` asked before each, so a wake ends
      # the sleep within a slice.
      #
      # @param seconds [Integer] the look's sleep
      # @param woken [Proc, nil] whether the driver was woken; nil when nothing can wake it
      # @return [Boolean] whether the driver was woken during the sleep
      sig { params(seconds: Integer, woken: T.nilable(Woken)).returns(T::Boolean) }
      def doze(seconds, woken)
        if woken.nil?
          @sleeper.call(seconds)
          return false
        end

        left = seconds
        while left.positive?
          return true if woken.call

          slice = [WAKE_SLICE, left].min
          @sleeper.call(slice)
          left -= slice
        end
        woken.call
      end

      # Read the runs in flight again.
      #
      # @return [Boolean] whether any moved
      sig { returns(T::Boolean) }
      def refresh_in_flight
        watched = @known.select { |_ref, run| run.in_flight? }
        latest = @runs.latest(watched.keys)
        moved = latest.reject { |ref, run| run == watched.fetch(ref) }
        @known.merge!(moved)
        !moved.empty?
      end

      # Say once, per dispatch of this driver's still queued past the
      # queue wait, that no runner of its label picked it up, naming the
      # two things the fleet owner checks: the repo in the pool's
      # `repos:`, the body in the group's admitted `workflows:`. Which
      # one applies is the group's to read, not the driver's.
      #
      # @return [void]
      sig { void }
      def report_unserved
        now = @clock.call
        @own.each do |ref, dispatched|
          next if dispatched.reported || now - dispatched.at < @queue_wait
          next unless @known[ref]&.status == Run::Status::Queued

          dispatched.reported = true
          @err.puts(
            "no runner picked up `#{dispatched.dispatch.runner}` for #{ref.owner_repo} within #{@queue_wait / 60} minutes — " \
              "ask the fleet owner whether #{ref.owner_repo} is in the pool's `repos:` " \
              "and whether #{DispatchWorkflow::BODY_PATH} is in the group's `workflows:`",
          )
        end
      end
    end
  end
end
