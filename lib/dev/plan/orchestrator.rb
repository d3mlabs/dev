# typed: strict
# frozen_string_literal: true

require "pathname"
require "set"
require_relative "build_event"
require_relative "derivation"
require_relative "dispatch"
require_relative "executor"
require_relative "graph_reader"
require_relative "issue_ref"
require_relative "node"
require_relative "pacing"
require_relative "reach"
require_relative "read_meter"
require_relative "run"
require_relative "state"

module Dev
  module Plan
    # The readiness-driven driver (plans#104, *the driver is
    # readiness-driven*, *the driver holds nothing GitHub does not*): one
    # `reconcile` reads the ref's reach off the store, asks the executor
    # for the runs it knows, derives every node's state, reports each as a
    # `state` event, and starts — through the executor — every node of
    # the reach whose blockers are done or built, as a node's pass for a
    # leaf and as its own driver for a sub-plan. Nothing is stored between
    # passes: a restarted driver derives the same answer, and two drivers
    # on one node converge through the executor's lock. `run` is the loop
    # plans#121 runs once per event: reconcile, wait for a run to finish
    # or the tick to pass, reconcile again while something is left to
    # run, then the tally. The tick (dev#1178) is what a mark made by
    # hand — a PR merged, an issue closed — reaches the stream by: no run
    # ends for it, so a derivation repeated only at a pass's end would
    # hold the last pass's answer until an unrelated node finished.
    #
    # What a pass schedules is the ref's subtree — a leaf itself, a plan's
    # direct nodes — an external blocker waiting in place; under `reach`
    # (plans#104, *a build is the ref's subtree; `--reach` is the selection
    # that follows blockers into other plans*) every upstream blocker the
    # reach followed is scheduled too, a sub-plan blocker as a driver. A
    # sub-plan's descendants are derived and reported on every pass, never
    # scheduled here: its driver schedules them. A held node is never
    # started and never lifted; a node whose repo the executor cannot run
    # is a placeholder; a manual node waits for a human.
    #
    # A driver can be paused (dev#1225): the `paused` reader it is built
    # with — a local driver's is its build record's flag — is asked once
    # per pass, before anything starts, and a pass that reads true
    # derives and reports as any pass does and starts nothing; what runs
    # finishes and is reaped as today. The loop goes on while the flag
    # holds, and the pass after it lifts dispatches. The flag is said on
    # the stream as a `pause` event when its value changes.
    #
    # Each pass says what it cost (plans#136): the read meter the store
    # records every query's `rateLimit` answer on is reset as the pass
    # starts and read as it ends, and the `budget` event carries the
    # pass's points, what is left of the hour and when it resets — once
    # per pass, never per query. A meter nothing writes into — a store
    # that meters nothing — says no budget.
    #
    # And each pass paces the next (plans#136, *pacing moves the next
    # pass, never changes the pass*): the tick the loop would wait — the
    # normal tick, or dev#1222's idle stretch of it — is handed to the
    # Pacing rule with the pass's budget and the time to the reset, and
    # comes back stretched when the passes it would make before the
    # reset cost more than the remainder less a fifth, cut to the reset
    # when it would cross it; a stretched tick is said as a `paced`
    # event. The pass itself is never changed: a paced driver reads and
    # derives exactly what an unpaced one does, later. At the reset the
    # budget is whole and the tick is the loop's own again.
    #
    # And each pass leaves what it read (plans#137, *the driver keeps it
    # fresh*): the `refresh` the driver is built with is handed the
    # pass's reach as the pass ends, after its events — a local driver's
    # writes the reach's pulled plan files under `.cursor/plans/`, so a
    # board derives from the directory what the driver derived from
    # GitHub. Nothing is read back from it: the refresh is a write of
    # the nodes the pass already holds, never a second read.
    class Orchestrator
      extend T::Sig

      # A bare build of a leaf whose blocker has no PR to stack on: the
      # leaf is the one node on its blockers' open PRs, so there is
      # nothing to stand it on until the blocker is built — which
      # `--reach` does first.
      class BlockedLeafError < RuntimeError; end

      # What the stream is told: one callable per event.
      Listener = T.type_alias { T.proc.params(event: BuildEvent).void }
      # The instant now, for a hold's remainder.
      Clock = T.type_alias { T.proc.returns(Time) }
      # Holding still for seconds with nothing in flight to attend.
      Sleeper = T.type_alias { T.proc.params(seconds: Numeric).void }
      # Whether the driver is paused, asked once per pass (dev#1225).
      Paused = T.type_alias { T.proc.returns(T::Boolean) }
      # What is done with a pass's reach as the pass ends (plans#137).
      Refresh = T.type_alias { T.proc.params(reach: Reach).void }
      # When the driver was last woken (dev#1281): the record's wake as
      # it now stands, nil while nothing touched it — read at each pass's
      # start and asked again while the driver waits.
      Wake = T.type_alias { T.proc.returns(T.nilable(Time)) }
      # Whether the driver's record carries a rework request for a node
      # (dev#1334), asked per member per pass.
      ReworkRequested = T.type_alias { T.proc.params(ref: IssueRef).returns(T::Boolean) }
      # The node's rework request taken back: dispatched, or dropped.
      ClearRework = T.type_alias { T.proc.params(ref: IssueRef).void }
      # The most ticks an idle loop stretches its wait to (dev#1222).
      IDLE_TICKS = 8
      # The clock and sleeper a driver runs on; a test hands its own.
      DEFAULT_CLOCK = T.let(-> { Time.now }, Clock)
      DEFAULT_SLEEPER = T.let(->(seconds) { sleep(seconds) }, Sleeper)
      # A driver with no flag to read — one in a job, one without a record — drives.
      DEFAULT_PAUSED = T.let(-> { false }, Paused)
      # A driver that leaves nothing of its reach — one in a job, a dry one.
      DEFAULT_REFRESH = T.let(->(_reach) {}, Refresh)
      # A driver with no record to read requests from — one in a job, one
      # without a record — is asked no rework, and has none to clear.
      DEFAULT_REWORK_REQUESTED = T.let(->(_ref) { false }, ReworkRequested)
      DEFAULT_CLEAR_REWORK = T.let(->(_ref) {}, ClearRework)

      # One reconcile's result: what was read, derived and started.
      class Pass
        extend T::Sig

        sig { returns(Reach) }
        attr_reader :reach

        # @return [Hash{IssueRef => Derivation::Derived}] every loaded node's state
        sig { returns(T::Hash[IssueRef, Derivation::Derived]) }
        attr_reader :derived

        # @return [Hash{IssueRef => Run}] the runs the executor knew
        sig { returns(T::Hash[IssueRef, Run]) }
        attr_reader :runs

        # @return [Array<IssueRef>] the nodes the build covers: the
        #   subtree (a plan's root excepted) and, under `reach`, the upstream
        sig { returns(T::Array[IssueRef]) }
        attr_reader :members

        # @return [Array<Dispatch>] what this pass started (or, dry, would have)
        sig { returns(T::Array[Dispatch]) }
        attr_reader :dispatched

        # @return [Boolean] whether the pass read the driver as paused, and so started nothing
        sig { returns(T::Boolean) }
        attr_reader :paused

        sig do
          params(
            reach: Reach,
            derived: T::Hash[IssueRef, Derivation::Derived],
            runs: T::Hash[IssueRef, Run],
            members: T::Array[IssueRef],
            dispatched: T::Array[Dispatch],
            paused: T::Boolean,
          ).void
        end
        def initialize(reach:, derived:, runs:, members:, dispatched:, paused:)
          @reach = reach
          @derived = derived
          @runs = runs
          @members = members
          @dispatched = dispatched
          @paused = paused
        end

        # @return [Hash{IssueRef => State}] each member's state
        sig { returns(T::Hash[IssueRef, State]) }
        def states
          members.to_h { |ref| [ref, derived.fetch(ref).state] }
        end

        # Whether a member is still open — not done, not closed without
        # a change: what a lull (nothing started, nothing in flight)
        # could still come out of, by a mark made by hand.
        #
        # @return [Boolean]
        sig { returns(T::Boolean) }
        def open_members?
          states.values.any? { |state| !state.finished? }
        end

        # @return [Hash{IssueRef => Pathname}] the worktree each member's
        #   run kept on this machine, for those that did
        sig { returns(T::Hash[IssueRef, Pathname]) }
        def worktrees
          members.to_h { |ref| [ref, runs[ref]&.worktree] }.compact
        end

        # @return [Hash{IssueRef => Pathname}] the log each member's run
        #   wrote on this machine, for those that did
        sig { returns(T::Hash[IssueRef, Pathname]) }
        def logs
          members.to_h { |ref| [ref, runs[ref]&.log] }.compact
        end

        # @param ref [IssueRef]
        # @return [State]
        sig { params(ref: IssueRef).returns(State) }
        def state(ref)
          derived.fetch(ref).state
        end

        # The same pass over the runs as they now stand — what a stop
        # reads back once the executor ended them, so the tally names
        # the worktree and log a stopped pass kept.
        #
        # @param runs [Hash{IssueRef => Run}]
        # @return [Pass]
        sig { params(runs: T::Hash[IssueRef, Run]).returns(Pass) }
        def with_runs(runs)
          Pass.new(reach: reach, derived: derived, runs: runs, members: members, dispatched: dispatched, paused: paused)
        end
      end

      # @param graph_reader [GraphReader] where the reach is read
      # @param executor [Executor] what runs the nodes
      # @param listener [Proc] told every event
      # @param requester [String] the login the dispatches carry
      # @param runner [String] the runner label a node's dispatch carries
      # @param watch_tick [Integer] the seconds a watching loop waits on
      #   the executor before it derives again, while something moves —
      #   the machine's `plan.watch_tick` setting; stretched up to
      #   IDLE_TICKS ticks while nothing does (dev#1222)
      # @param reach [Boolean] `--reach`: follow the subtree's blockers into other plans
      # @param model [String, nil] `--model`, passed to every node built
      # @param dry [Boolean] derive and report, start nothing
      # @param driver_run [String, nil] this driver's run URL; nil on a laptop
      # @param driver_runner [String, nil] the runner label a sub-plan's
      #   driver dispatch carries — the orchestrator pool; the node's label when nil
      # @param clock [Proc] the instant now — what a hold measures its remainder against
      # @param sleeper [Proc] how the loop holds still for seconds with no run in flight
      # @param paused [Proc] whether the driver is paused, asked once per
      #   pass before anything starts — a local driver's record's flag;
      #   a driver with no record drives
      # @param attended [Boolean] whether a watcher with a screen sits over
      #   the driver — one that can end it: an attended driver idles at a
      #   lull while a member is open, an unattended one ends there
      # @param meter [ReadMeter] the meter the store records each query's
      #   cost on — the same instance, so a pass reads what its walk cost;
      #   one nothing writes into says no budget, and paces nothing
      # @param refresh [Proc] handed each pass's reach as the pass ends,
      #   after its events — a local driver's writes the reach's pulled
      #   plan files (plans#137); a driver with nothing to leave does nothing
      # @param wake [Proc, nil] when the driver was last woken — a local
      #   driver's record's wake (dev#1281): a wait between passes ends
      #   within a second of it moving, and the next pass is at once; nil
      #   for a driver nothing can wake — one in a job, one without a
      #   record — whose waits run whole
      # @param rework_requested [Proc] whether the driver's record carries
      #   a rework request for a node (dev#1334) — a local driver's
      #   record's; a driver without a record is asked none
      # @param clear_rework [Proc] the node's request taken back — as its
      #   rework pass dispatches, or when its PR is no rework's anymore
      sig do
        params(
          graph_reader: GraphReader,
          executor: Executor,
          listener: Listener,
          requester: String,
          runner: String,
          watch_tick: Integer,
          reach: T::Boolean,
          model: T.nilable(String),
          dry: T::Boolean,
          driver_run: T.nilable(String),
          driver_runner: T.nilable(String),
          clock: Clock,
          sleeper: Sleeper,
          paused: Paused,
          attended: T::Boolean,
          meter: ReadMeter,
          refresh: Refresh,
          wake: T.nilable(Wake),
          rework_requested: ReworkRequested,
          clear_rework: ClearRework,
        ).void
      end
      def initialize(graph_reader:, executor:, listener:, requester:, runner:, watch_tick:, reach: false, model: nil, dry: false,
        driver_run: nil, driver_runner: nil, clock: DEFAULT_CLOCK, sleeper: DEFAULT_SLEEPER, paused: DEFAULT_PAUSED, attended: false,
        meter: ReadMeter.new, refresh: DEFAULT_REFRESH, wake: nil, rework_requested: DEFAULT_REWORK_REQUESTED,
        clear_rework: DEFAULT_CLEAR_REWORK)
        @graph_reader = graph_reader
        @executor = executor
        @listener = listener
        @requester = requester
        @runner = runner
        @watch_tick = watch_tick
        @reach = reach
        @model = model
        @dry = dry
        @driver_run = driver_run
        @driver_runner = T.let(driver_runner || runner, String)
        @clock = clock
        @sleeper = sleeper
        @paused = paused
        @attended = attended
        @meter = meter
        @refresh = refresh
        @wake = wake
        @rework_requested = rework_requested
        @clear_rework = clear_rework
        # The wake as the pass under way read it at its start: a wake
        # that differs after the pass is what ends the wait. Read once
        # per pass, so several touches during one pass are one more
        # pass, not several.
        @wake_mark = T.let(nil, T.nilable(Time))
        @pacing = T.let(Pacing.new, Pacing)
        # The flag as the stream last heard it — not a fact of the build
        # (each pass reads the flag itself) but the stream's economy: the
        # `pause` event is said when the value changes, and a driver is
        # driving until it says otherwise.
        @said_paused = T.let(false, T::Boolean)
      end

      # The plans a `reach` build enters beyond the ref's subtree, each
      # with the nodes it runs there — what the CLI says before the first
      # pass, as information. Empty without `reach`: a bare build never
      # leaves the subtree.
      #
      # @param plan [IssueRef]
      # @return [Hash{IssueRef => Array<IssueRef>}] by the plan's root
      sig { params(plan: IssueRef).returns(T::Hash[IssueRef, T::Array[IssueRef]]) }
      def departures(plan)
        return {} unless @reach

        reach = @graph_reader.reach(plan)
        _runs, derivation = derive(reach)
        pending = upstream_scheduled(reach).reject { |ref| derivation.satisfies_dependents?(ref) }
        pending.group_by { |ref| reach.plan_root_of(ref).ref }
      end

      # One pass: read, derive, report, start what is ready — nothing
      # while the driver is paused (dev#1225) — then report what was
      # started as its run now is, and say what the pass cost. The first
      # report is what `dry` prints and what the refusals read; the
      # second is the stream's last word on a dispatched node until the
      # next pass — `running` or `queued`, as the executor answered,
      # never the `ready` it was started from (dev#1162). Last, the reach
      # is handed to the refresh (plans#137). The wake is read first
      # (dev#1281): what touches it from here on wakes the driver after
      # this pass. A rework request (dev#1334) on a node whose PR is no
      # rework's anymore — a base, merged, gone — is dropped before the
      # states are said, and said itself; one on a 💥 or ❌ PR makes the
      # built node startable, as a rework.
      #
      # @param plan [IssueRef] the ref the build stands on
      # @return [Pass]
      # @raise [BlockedLeafError] a bare build of a leaf a blocker with no PR to stack on holds back
      # @raise [Store::UnreadableError] when the ref itself cannot be read
      sig { params(plan: IssueRef).returns(Pass) }
      def reconcile(plan)
        @wake_mark = @wake&.call
        @meter.reset
        reach = @graph_reader.reach(plan)
        runs, derivation = derive(reach)
        derived = derivation.call
        members = members_of(reach)
        refuse_blocked_leaf(reach, derived)
        paused = @paused.call
        say_paused(reach, paused)
        drop_stale_reworks(reach, derived) unless paused || @dry
        members.each { |ref| emit_state(reach, ref, derived.fetch(ref), runs[ref]) }
        ready = paused ? [] : scheduled(reach).select { |ref| startable?(reach, ref, derived, runs) }
        started = ready.to_h { |ref| [ref, start(reach, ref, rework: derived.fetch(ref).state == State::Built)] }
        report_started(reach, runs, started.transform_values(&:last).compact)
        say_budget(reach)
        @refresh.call(reach)
        Pass.new(reach: reach, derived: derived, runs: runs, members: members, dispatched: started.values.map(&:first), paused: paused)
      end

      # The loop: reconcile, and while something is left to run — a pass
      # started something, a run is in flight, or the driver is paused
      # and so may yet have something to start (dev#1225) — wait for the
      # executor, at most one tick, and reconcile again; then the tally.
      # A tick that ended no run is a pass like any other: every member's
      # state said again, as GitHub now shows it, and nothing started
      # that is not ready — a node still running is `running`. Without
      # `watch` (or under `dry`) one pass and the tally.
      #
      # The wait is one tick while something moves; a pass that derived
      # every state as the pass before did and started nothing doubles
      # the next wait, up to IDLE_TICKS ticks, and a pass that changed
      # anything brings it back — a reach read per pass is the loop's
      # cost against GitHub's hourly budget, and a plan waiting on its
      # passes has nothing to learn from the budget (dev#1222). The wait
      # is stretched further when the hour's remainder, less a fifth,
      # would not pay for the passes to the reset at this pass's cost —
      # said as a `paced` event — and never crosses the reset
      # (plans#136). A read
      # GitHub refuses for that budget mid-loop holds the driver until
      # the reset the store names — said as a `wait` event; the executor
      # attended meanwhile, so a pass that ends during the hold is read
      # when the loop passes again — then the loop goes on. Any other
      # error out of a pass after the first writes the tally as the last
      # pass left it, the error on it, and propagates: a driver that has
      # passed once never ends without its last word. The first pass's
      # errors are the caller's: nothing to tally.
      #
      # A stop (Ctrl-C at the driver, `dev plan stop`; dev#1161) lands as
      # an Interrupt wherever the loop is: the executor ends the runs in
      # flight it can — a dispatched run is GitHub's and goes on — and
      # the tally is written as the last pass left it — the nodes whose
      # pass was ended under `stopped`, each with the worktree and log
      # its pass kept; the nodes whose run goes on under `continuing`
      # (dev#1213) — so a watcher has the build's last word, and the
      # driver ends as on any other tally.
      #
      # @param plan [IssueRef]
      # @param watch [Boolean]
      # @return [BuildEvent::Tally] what the build ended on, already emitted
      # @raise [StandardError] the first pass's error as it came; a later pass's once the tally is emitted
      sig { params(plan: IssueRef, watch: T::Boolean).returns(BuildEvent::Tally) }
      def run(plan, watch:)
        pass = T.let(nil, T.nilable(Pass))
        stopped = T.let([], T::Array[IssueRef])
        continuing = T.let([], T::Array[IssueRef])
        error = T.let(nil, T.nilable(StandardError))
        begin
          pass = reconcile(plan)
          loop_until_done(plan, pass) { |last| pass = last } if watch && !@dry
        rescue Interrupt
          stopped = @executor.stop
          if pass
            runs = @executor.status(pass.members)
            continuing = runs.select { |_ref, run| run.in_flight? && run.page? }.keys
            pass = pass.with_runs(runs)
          end
        rescue StandardError => e
          raise if pass.nil?

          error = e
        end
        tally = tally_of(plan, pass, stopped, continuing, error)
        emit(tally)
        raise error if error

        tally
      end

      private

      # The watching loop after the first pass: while something is left
      # to run — the last pass started something, a run is in flight, or
      # the driver is paused — wait, then pass again; each pass handed to
      # the block as it ends. A paused pass is idle like any other that
      # moved nothing, so the wait stretches under it: a lifted flag is
      # read within the tick the loop is at. An attended driver stays
      # past a lull too — nothing started, nothing in flight, a member
      # still open — since a board sits over it that ends it on `q`; an
      # unattended one ends at the lull, as nobody would end it. Every
      # wait, the first included, is the idle tick paced to the last
      # pass's budget — paced only when there is a wait to pace: a pass
      # the loop ends on says no `paced`. A wake moved since the pass
      # began ends the wait within a slice (dev#1281): the next pass is
      # at once, and the idle tick stretches as it would have — the wait
      # that was cut short was still the tick's.
      #
      # @param plan [IssueRef]
      # @param first [Pass] the first pass
      # @yieldparam pass [Pass] each later pass
      # @return [void]
      sig { params(plan: IssueRef, first: Pass, block: T.proc.params(pass: Pass).void).void }
      def loop_until_done(plan, first, &block)
        pass = first
        idle_tick = @watch_tick
        while pass.paused || !pass.dispatched.empty? || @executor.in_flight? || (@attended && pass.open_members?)
          attend(paced_tick(pass, idle_tick), wakeable: true)
          last = pass
          pass = pass_or_hold(plan, last)
          idle_tick = idle?(last, pass) ? [idle_tick * 2, @watch_tick * IDLE_TICKS].min : @watch_tick
          yield pass
        end
      end

      # The tick to wait after a pass: the idle tick handed to the pacing
      # rule with the pass's budget and the time to the reset, said as
      # `paced` when it came back stretched; the idle tick as it is when
      # no read was metered.
      #
      # @param pass [Pass] the pass just ended, whose scope the event names
      # @param idle_tick [Integer] the normal tick, or its idle stretch
      # @return [Integer] seconds
      sig { params(pass: Pass, idle_tick: Integer).returns(Integer) }
      def paced_tick(pass, idle_tick)
        budget = @meter.budget
        return idle_tick if budget.nil?

        seconds_to_reset = (budget.resets_at - @clock.call).ceil
        tick = @pacing.tick(remaining: budget.remaining, cost: budget.cost, tick: idle_tick, seconds_to_reset: seconds_to_reset)
        emit(BuildEvent::Paced.new(plan: pass.reach.scope, tick: tick, resets_at: budget.resets_at)) if tick > idle_tick
        tick
      end

      # The flag's change, said once: before the first pass a driver is
      # driving, so a driver started paused says so on its first pass.
      #
      # @param reach [Reach]
      # @param paused [Boolean] the flag as this pass read it
      # @return [void]
      sig { params(reach: Reach, paused: T::Boolean).void }
      def say_paused(reach, paused)
        return if paused == @said_paused

        @said_paused = paused
        emit(BuildEvent::Paused.new(plan: reach.scope, paused: paused))
      end

      # What the pass cost, as the meter tallied its reads: said once,
      # after the pass's states; nothing when no read was metered.
      #
      # @param reach [Reach]
      # @return [void]
      sig { params(reach: Reach).void }
      def say_budget(reach)
        budget = @meter.budget
        return if budget.nil?

        emit(BuildEvent::Budget.new(plan: reach.scope, budget: budget))
      end

      # One pass — or, when GitHub refuses the read for its budget, the
      # hold it asks for, said once, and the pass after it.
      #
      # @param plan [IssueRef]
      # @param last [Pass] the pass before, whose scope the wait names
      # @return [Pass]
      sig { params(plan: IssueRef, last: Pass).returns(Pass) }
      def pass_or_hold(plan, last)
        reconcile(plan)
      rescue Store::RateLimitedError => e
        emit(BuildEvent::Waiting.new(plan: last.reach.scope, until_at: e.resets_at, reason: e.message))
        hold_until(e.resets_at)
        retry
      end

      # Hold still until the instant, attending the executor meanwhile.
      # No wake cuts a hold short: the store refused the read for its
      # budget, and a pass before the reset would be refused again.
      #
      # @param instant [Time]
      # @return [void]
      sig { params(instant: Time).void }
      def hold_until(instant)
        loop do
          remaining = (instant - @clock.call).ceil
          break if remaining <= 0

          attend(remaining, wakeable: false)
        end
      end

      # Hold still for at most the seconds: on the executor while a run
      # is in flight, so a pass that ends is reaped as it would be at a
      # tick; asleep otherwise — an executor with nothing in flight
      # returns at once, and a paused driver with nothing running would
      # otherwise spin. A wakeable wait with a wake to read ends within
      # a slice of the wake moving — at once when it moved during the
      # pass — whichever way it is held.
      #
      # @param seconds [Integer]
      # @param wakeable [Boolean] whether a wake ends the wait
      # @return [void]
      sig { params(seconds: Integer, wakeable: T::Boolean).void }
      def attend(seconds, wakeable:)
        woken = (wakeable && @wake) ? -> { woken? } : nil
        return if woken&.call

        if @executor.in_flight?
          @executor.wait(timeout: seconds, woken: woken)
        elsif woken
          doze(seconds, woken)
        else
          @sleeper.call(seconds)
        end
      end

      # Sleep the seconds in slices of WAKE_SLICE, the wake asked after
      # each: how a driver with nothing in flight is woken.
      #
      # @param seconds [Integer]
      # @param woken [Proc] whether the driver was woken
      # @return [void]
      sig { params(seconds: Integer, woken: Executor::Woken).void }
      def doze(seconds, woken)
        left = seconds
        while left.positive?
          slice = [Executor::WAKE_SLICE, left].min
          @sleeper.call(slice)
          left -= slice
          return if woken.call
        end
      end

      # @return [Boolean] whether the wake moved since the pass under way read it
      sig { returns(T::Boolean) }
      def woken?
        wake = @wake
        !wake.nil? && wake.call != @wake_mark
      end

      # Whether a pass moved nothing: every state as the pass before
      # derived it, and nothing started.
      #
      # @param last [Pass]
      # @param pass [Pass]
      # @return [Boolean]
      sig { params(last: Pass, pass: Pass).returns(T::Boolean) }
      def idle?(last, pass)
        pass.dispatched.empty? && pass.states == last.states
      end

      # The tally: each node under the state the last derivation left it
      # in — a node whose pass the stop ended was running, which no
      # count names, so it appears under `stopped` alone, with the
      # worktree and log its ended pass left; one whose run the stop
      # left to GitHub, under `continuing` alone.
      #
      # @param plan [IssueRef] the ref the build stands on
      # @param pass [Pass, nil] the last pass; none when the stop came before the first ended
      # @param stopped [Array<IssueRef>] the nodes whose pass the stop ended
      # @param continuing [Array<IssueRef>] the nodes whose run on the forge the stop left in flight
      # @param error [StandardError, nil] the error the loop ended on, when it did
      # @return [BuildEvent::Tally]
      sig do
        params(plan: IssueRef, pass: T.nilable(Pass), stopped: T::Array[IssueRef], continuing: T::Array[IssueRef], error: T.nilable(StandardError))
          .returns(BuildEvent::Tally)
      end
      def tally_of(plan, pass, stopped, continuing, error)
        return BuildEvent::Tally.new(plan: plan.to_s, states: {}, stopped: stopped) if pass.nil?

        BuildEvent::Tally.new(
          plan: pass.reach.scope, states: pass.states, stopped: stopped, continuing: continuing, worktrees: pass.worktrees, logs: pass.logs,
          error: error&.message,
        )
      end

      sig { params(event: BuildEvent).void }
      def emit(event)
        @listener.call(event)
      end

      # @param reach [Reach]
      # @param ref [IssueRef]
      # @param derived [Derivation::Derived]
      # @param run [Run, nil]
      # @return [void]
      sig { params(reach: Reach, ref: IssueRef, derived: Derivation::Derived, run: T.nilable(Run)).void }
      def emit_state(reach, ref, derived, run)
        emit(BuildEvent::NodeState.new(
          node: reach.node(ref), derived: derived, run: run, external: reach.external?(ref), rework_requested: @rework_requested.call(ref),
        ))
      end

      # The nodes this pass started, derived again over the runs the
      # executor answered for them: `running` for a pass in this process,
      # `queued` or `running` for one dispatched. Nothing under `dry`,
      # which starts nothing and so has no run to say.
      #
      # @param reach [Reach]
      # @param runs [Hash{IssueRef => Run}] the runs the pass derived from
      # @param started [Hash{IssueRef => Run}] each started node's run
      # @return [void]
      sig { params(reach: Reach, runs: T::Hash[IssueRef, Run], started: T::Hash[IssueRef, Run]).void }
      def report_started(reach, runs, started)
        return if started.empty?

        derivation = derivation_of(reach, runs.merge(started))
        started.each { |ref, run| emit_state(reach, ref, derivation.of(ref), run) }
      end

      # The executor's runs and the derivation over them. A plan's own run
      # is a driver of it, so the executor is asked about the plans this
      # driver starts — a sub-plan blocker — and every node, never about
      # the plan being driven or one above it: that run is this driver's
      # own, when dispatched, and would keep it watching itself.
      #
      # @param reach [Reach]
      # @return [Array(Hash{IssueRef => Run}, Derivation)] the runs and the
      #   derivation over them, every loaded node derived
      sig { params(reach: Reach).returns([T::Hash[IssueRef, Run], Derivation]) }
      def derive(reach)
        started_here = scheduled(reach)
        asked = reach.nodes.keys.select { |ref| !reach.plans.key?(ref) || started_here.include?(ref) }
        runs = @executor.status(asked)
        derivation = derivation_of(reach, runs)
        derivation.call
        [runs, derivation]
      end

      # The derivation over the reach and some runs, the nodes of repos
      # the executor cannot run as placeholders.
      #
      # @param reach [Reach]
      # @param runs [Hash{IssueRef => Run}]
      # @return [Derivation]
      sig { params(reach: Reach, runs: T::Hash[IssueRef, Run]).returns(Derivation) }
      def derivation_of(reach, runs)
        placeholders = reach.nodes.values.select { |node| node.open? && !node.plan? && !@executor.runnable?(node.repo) }
        Derivation.new(reach: reach, runs: runs, placeholders: placeholders.map(&:ref).to_set)
      end

      # @param reach [Reach]
      # @return [Array<IssueRef>] the subtree (a plan's own root excepted)
      #   then, under `reach`, the upstream, in the reach's order — the
      #   reach's own rule, which a board over the record shares
      sig { params(reach: Reach).returns(T::Array[IssueRef]) }
      def members_of(reach)
        reach.members(upstream: @reach)
      end

      # What this driver starts: the leaf itself or the plan's direct
      # nodes, then, under `reach`, the upstream's top-level blockers.
      #
      # @param reach [Reach]
      # @return [Array<IssueRef>]
      sig { params(reach: Reach).returns(T::Array[IssueRef]) }
      def scheduled(reach)
        root = T.must(reach.root)
        own = reach.leaf? ? [root] : T.must(reach.plans[root]).nodes.map(&:ref)
        @reach ? own + upstream_scheduled(reach) : own
      end

      # The upstream blockers this driver would start: each followed ref
      # whose parent the reach did not follow too — a sub-plan blocker
      # itself, never its nodes.
      #
      # @param reach [Reach]
      # @return [Array<IssueRef>]
      sig { params(reach: Reach).returns(T::Array[IssueRef]) }
      def upstream_scheduled(reach)
        reach.nodes.keys.select do |ref|
          next false unless reach.upstream.include?(ref)

          parent = reach.node(ref).parent
          parent.nil? || !reach.upstream.include?(parent)
        end
      end

      # Ready, and not already run to success by this executor: a pass
      # that succeeded left its mark on GitHub — a PR, a completed
      # closure — and the store shows it on the next read; starting the
      # node again in the gap would run it twice. Or built on a 💥 or ❌
      # PR with a rework asked of this driver (dev#1334) and no pass of
      # the node in flight: the rework is its pass.
      #
      # @param reach [Reach]
      # @param ref [IssueRef]
      # @param derived [Hash{IssueRef => Derivation::Derived}]
      # @param runs [Hash{IssueRef => Run}]
      # @return [Boolean]
      sig do
        params(reach: Reach, ref: IssueRef, derived: T::Hash[IssueRef, Derivation::Derived], runs: T::Hash[IssueRef, Run]).returns(T::Boolean)
      end
      def startable?(reach, ref, derived, runs)
        run = runs[ref]
        state = derived.fetch(ref).state
        return run&.outcome != Run::Outcome::Success if state == State::Ready

        reworkable?(reach, ref, derived) && @rework_requested.call(ref) && !(run&.in_flight?)
      end

      # Whether a rework pass mends the node as it stands (dev#1334):
      # built on an open PR that is 💥 conflicting or ❌ red. A base, a
      # merged PR, a node with none is no rework's.
      #
      # @param reach [Reach]
      # @param ref [IssueRef]
      # @param derived [Hash{IssueRef => Derivation::Derived}]
      # @return [Boolean]
      sig { params(reach: Reach, ref: IssueRef, derived: T::Hash[IssueRef, Derivation::Derived]).returns(T::Boolean) }
      def reworkable?(reach, ref, derived)
        return false unless derived.fetch(ref).state == State::Built

        pull_request = reach.node(ref).pull_request
        !pull_request.nil? && !pull_request.merged? && pull_request.standing.reworkable?
      end

      # The rework requests this driver's nodes carry that no rework mends
      # anymore (dev#1334) — the PR became a base, merged or went since the
      # ask — taken back undispatched and said: one request is one pass or
      # none, never a pass on a PR nobody needs reworked.
      #
      # @param reach [Reach]
      # @param derived [Hash{IssueRef => Derivation::Derived}]
      # @return [void]
      sig { params(reach: Reach, derived: T::Hash[IssueRef, Derivation::Derived]).void }
      def drop_stale_reworks(reach, derived)
        scheduled(reach).each do |ref|
          next unless @rework_requested.call(ref) && !reworkable?(reach, ref, derived)

          @clear_rework.call(ref)
          emit(BuildEvent::ReworkDropped.new(node: reach.node(ref)))
        end
      end

      # A bare build of a leaf is the leaf on its blockers' open PRs: a
      # blocker with none is refused naming it and the selection that
      # builds it first — a `reach` build runs the blocker instead. A
      # blocker that is built but whose PR is no base (conflicting, red;
      # dev#1180) is refused naming the PR: no selection mends it — a
      # rework does, and the driver dispatches one only for the request a
      # hand wrote into its record (`startable?`, dev#1334; plans#128).
      #
      # @param reach [Reach]
      # @param derived [Hash{IssueRef => Derivation::Derived}]
      # @return [void]
      # @raise [BlockedLeafError]
      sig { params(reach: Reach, derived: T::Hash[IssueRef, Derivation::Derived]).void }
      def refuse_blocked_leaf(reach, derived)
        return if @reach || !reach.leaf?

        root = T.must(reach.root)
        state = derived.fetch(root)
        return unless state.state == State::Blocked

        remedy =
          if state.waits_on.all? { |wait| derived[wait.ref]&.state == State::Built }
            "a blocker whose PR is no base until it merges cleanly and green"
          else
            "a blocker with no PR to stack on; `--reach` builds it first"
          end
        raise BlockedLeafError, "#{root} is #{state.reason(from: root.owner_repo)} — #{remedy}"
      end

      # Start one ready node through the executor — its pass for a leaf,
      # its driver for a sub-plan — and say so. A rework's request is
      # cleared as it dispatches (dev#1334): one request is one pass. A
      # dry run dispatches nothing and so clears nothing.
      #
      # @param reach [Reach]
      # @param ref [IssueRef]
      # @param rework [Boolean] whether the pass reworks the node's PR
      # @return [Array(Dispatch, Run | nil)] the dispatch and the run the
      #   executor answered; no run under `dry`
      sig { params(reach: Reach, ref: IssueRef, rework: T::Boolean).returns([Dispatch, T.nilable(Run)]) }
      def start(reach, ref, rework:)
        dispatch = dispatch_of(reach, reach.node(ref), rework: rework)
        run = @dry ? nil : @executor.dispatch(dispatch)
        @clear_rework.call(ref) if rework && !@dry
        emit(BuildEvent::Dispatched.new(dispatch: dispatch, run: run, dry: @dry))
        [dispatch, run]
      end

      # @param reach [Reach]
      # @param node [Node]
      # @param rework [Boolean] whether the pass reworks the node's PR
      # @return [Dispatch] a driver for a sub-plan; the node's pass, on its
      #   blockers' open PRs, otherwise
      sig { params(reach: Reach, node: Node, rework: T::Boolean).returns(Dispatch) }
      def dispatch_of(reach, node, rework:)
        if node.plan?
          Dispatch.new(plan: node.ref, node: nil, requester: @requester, id: Dispatch.mint_id, model: @model,
            driver_run: @driver_run, runner: @driver_runner, title: node.title)
        else
          Dispatch.new(
            plan: node.parent || node.ref, node: node.ref, bases: bases_of(reach, node), requester: @requester,
            id: Dispatch.mint_id, model: @model, driver_run: @driver_run, runner: @runner, title: node.title, rework: rework,
          )
        end
      end

      # The blockers' open PR heads, in edge order — what the pass stacks on.
      #
      # @param reach [Reach]
      # @param node [Node]
      # @return [Array<String>]
      sig { params(reach: Reach, node: Node).returns(T::Array[String]) }
      def bases_of(reach, node)
        node.blocked_by.filter_map do |blocker|
          pull_request = reach.include?(blocker) ? reach.node(blocker).pull_request : nil
          pull_request.head if pull_request && !pull_request.merged?
        end
      end
    end
  end
end
