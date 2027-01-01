# typed: strict
# frozen_string_literal: true

require "pathname"
require "set"
require_relative "../value_equality"
require_relative "build_event"
require_relative "check"
require_relative "checks"
require_relative "derivation"
require_relative "dispatch"
require_relative "driver_identity"
require_relative "event"
require_relative "executor"
require_relative "graph_reader"
require_relative "issue_ref"
require_relative "issues"
require_relative "node"
require_relative "pacing"
require_relative "reach"
require_relative "read_meter"
require_relative "requester"
require_relative "rework_ledger"
require_relative "rework_rule"
require_relative "run"
require_relative "state"

module Dev
  module Plan
    # The readiness-driven driver (plans#104, *the driver is
    # readiness-driven*, *the driver holds nothing GitHub does not*): one
    # `reconcile` reads the ref's reach off the store, runs `graph
    # --check`'s rules over it and says each finding, asks the executor
    # for the runs it knows, derives every node's state, reports each as a
    # `state` event, and starts — through the executor — every leaf of
    # the reach whose blockers are done or built, at any depth, as the
    # node's pass; a plan with a check failure is derived and reported
    # and starts nothing, since it does not build until fixed. A
    # sub-plan is derived from its nodes and never started
    # (plans#139, *one driver per tree*): one driver drives the whole
    # tree, so no child driver, no child stream and no run is ever
    # recorded against a sub-plan. Nothing is stored between
    # passes: a restarted driver derives the same answer, and two drivers
    # on one node converge through the executor's lock. `run` is the loop
    # plans#121 runs once per event: reconcile, wait for a run to finish
    # or the tick to pass, reconcile again while something is left to
    # run, then the tally. The tick (dev#1178) is what a mark made by
    # hand — a PR merged, an issue closed — reaches the stream by: no run
    # ends for it, so a derivation repeated only at a pass's end would
    # hold the last pass's answer until an unrelated node finished.
    #
    # `handle` is the same pass told where to look (plans#121, *the
    # orchestrator is dev's*, *an event is a trigger, not a message*): an
    # `Event` names a node, `affected_plans` resolves the plans a change
    # there reaches — the node's own, and every plan with a node blocked
    # by it or by a plan above it — and each is passed over under its
    # tick lock, the states said and the dispatches made confined to the
    # node, its plan chain and, transitively while readiness changes,
    # what they block. Nothing of the event is believed beyond the ref:
    # the store and the executor are read as on any pass, so a duplicate
    # or a late delivery derives the same answer and dispatches nothing
    # twice — a node running or done reads so. A `Reconcile` is the whole
    # pass over every active plan of the driver identity: open, assigned
    # to it, not held.
    #
    # What a pass schedules is every leaf of the ref's subtree — a leaf
    # itself, a plan's nodes and its sub-plans' nodes however deep — an
    # external blocker waiting in place; under `reach` (plans#104, *a
    # build is the ref's subtree; `--reach` is the selection that follows
    # blockers into other plans*) every upstream leaf the reach followed
    # is scheduled too, a sub-plan blocker through its leaves. A held node
    # is never started and never lifted; a node whose repo the executor
    # cannot run is a placeholder; a manual node waits for a human.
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
    #
    # Under a rework rule (dev#1338; plans#128's phase 1) a built node
    # whose PR is 💥 or ❌ derives `rework` while the rule allows — the
    # passes spent under the checkout's `plan: rework:` cap, the last
    # commit on the branch the driver's own — and is started as a `ready`
    # one is, its pass the `--rework` one; each such pass is counted on
    # the PR through the ledger before it dispatches, and the cap spent
    # is said there once, the node staying `built` with the verdict as
    # its reason. A hand's request (plans#128, *a hand's request is the
    # `rework` label on the node*) is the `rework` label on the node,
    # read off the node by whichever driver derives it: a built node
    # whose PR is 💥 or ❌ and carries it derives `rework` whatever the
    # verdict, and this driver lifts the label through `issues` as it
    # dispatches the rework pass — before the executor is called, so a
    # second driver of the node finds the label gone — and lifts it
    # undispatched from a node whose PR became a base or merged, saying
    # so as a `rework_dropped` event. A driver without the rule — a
    # job's, a dry one in tests — derives no `rework` of its own, but
    # still answers the label.
    #
    # And each pass runs under the plan's tick lock (plans#139, *ticks of
    # one plan are serialized within a relay*): the `tick_lock` the
    # driver is built with is handed the plan and the pass, and runs the
    # pass holding the plan — a local driver's is the machine's lock on
    # the plan's ref, beside the node locks, so a second driver of the
    # plan on the machine passes after this one, never inside it; a
    # driver's two passes never overlap in any case. What the lock
    # closes is the window between a dispatch and its listing, for the
    # relays that share a machine; across machines the executor's
    # listing and its lock converge them.
    class Orchestrator
      extend T::Sig

      # A bare build of a leaf whose blocker has no PR to stack on: the
      # leaf is the one node on its blockers' open PRs, so there is
      # nothing to stand it on until the blocker is built — which
      # `--reach` does first.
      class BlockedLeafError < RuntimeError; end

      # The `rework` label still on a node after the driver lifted it:
      # the issues port answered the removal, and the labels read back
      # carry the label — a dispatch over it would be asked again by the
      # next pass, so the driver stops instead.
      class ReworkLabelError < RuntimeError; end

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
      # A blocker outside the subtree claimed for the identity at the
      # moment a `reach` pass would start it (plans#139, *driving is
      # claiming*; dev#1296): the assignee write, answered with the
      # assignees read back — which may name another relay that claimed
      # first, and then the node is theirs.
      Claim = T.type_alias { T.proc.params(ref: IssueRef, identity: DriverIdentity).returns(T::Array[String]) }
      # The most ticks an idle loop stretches its wait to (dev#1222).
      IDLE_TICKS = 8
      # The clock and sleeper a driver runs on; a test hands its own.
      DEFAULT_CLOCK = T.let(-> { Time.now }, Clock)
      DEFAULT_SLEEPER = T.let(->(seconds) { sleep(seconds) }, Sleeper)
      # A driver with no flag to read — one in a job, one without a record — drives.
      DEFAULT_PAUSED = T.let(-> { false }, Paused)
      # A driver that leaves nothing of its reach — one in a job, a dry one.
      DEFAULT_REFRESH = T.let(->(_reach) {}, Refresh)

      # What a `reach` build does in one plan beyond the ref's subtree
      # (dev#1163; plans#139, *driving is claiming*): the leaves it runs
      # there — its own, and the unowned ones it claims as it starts them
      # — and the leaves it waits on, each another identity's to drive.
      class Departure < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :runs, T::Array[IssueRef]
        const :waits_on, T::Hash[IssueRef, DriverIdentity]

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [runs, waits_on]
        end
      end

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

        # @return [Array<Check>] what `graph --check` found over the reach, failures and notices
        sig { returns(T::Array[Check]) }
        attr_reader :checks

        sig do
          params(
            reach: Reach,
            derived: T::Hash[IssueRef, Derivation::Derived],
            runs: T::Hash[IssueRef, Run],
            members: T::Array[IssueRef],
            dispatched: T::Array[Dispatch],
            paused: T::Boolean,
            checks: T::Array[Check],
          ).void
        end
        def initialize(reach:, derived:, runs:, members:, dispatched:, paused:, checks: [])
          @reach = reach
          @derived = derived
          @runs = runs
          @members = members
          @dispatched = dispatched
          @paused = paused
          @checks = checks
        end

        # Whether the plan builds: no check failure stands over it. A
        # failing plan is derived and reported, and starts nothing.
        #
        # @return [Boolean]
        sig { returns(T::Boolean) }
        def buildable?
          checks.none?(&:failure?)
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
          Pass.new(reach: reach, derived: derived, runs: runs, members: members, dispatched: dispatched, paused: paused, checks: checks)
        end
      end

      # What handling one event came to (plans#121): the pass over each
      # plan the event reached, by the plan's root — what changed, for
      # the relay to report, and what was dispatched.
      class Handled
        extend T::Sig

        # @return [Event] the event handled
        sig { returns(Event) }
        attr_reader :event

        # @return [Hash{IssueRef => Pass}] the pass over each affected plan, by its root
        sig { returns(T::Hash[IssueRef, Pass]) }
        attr_reader :passes

        # @param event [Event]
        # @param passes [Hash{IssueRef => Pass}]
        sig { params(event: Event, passes: T::Hash[IssueRef, Pass]).void }
        def initialize(event:, passes:)
          @event = event
          @passes = passes
        end

        # @return [Array<IssueRef>] the plans the event reached, in the order passed
        sig { returns(T::Array[IssueRef]) }
        def plans
          passes.keys
        end

        # The states the event changed — each derived node's, over every
        # plan passed: the event's node, its plan chain and what they
        # block, or every member under a `Reconcile`.
        #
        # @return [Hash{IssueRef => State}]
        sig { returns(T::Hash[IssueRef, State]) }
        def states
          passes.values.map(&:states).reduce({}) { |all, states| all.merge(states) }
        end

        # @return [Array<Dispatch>] everything the passes started, in order
        sig { returns(T::Array[Dispatch]) }
        def dispatched
          passes.values.flat_map(&:dispatched)
        end
      end

      # How a pass holds its plan (plans#139): handed the plan and the
      # pass, runs the pass under the plan's tick lock and answers what
      # the pass answered.
      TickLock = T.type_alias { T.proc.params(plan: IssueRef, pass: T.proc.returns(Pass)).returns(Pass) }
      # A driver that holds nothing for a pass — one whose relay
      # serializes its ticks itself, or a test's — passes at once.
      DEFAULT_TICK_LOCK = T.let(->(_plan, pass) { pass.call }, TickLock)

      # @param graph_reader [GraphReader] where the reach is read
      # @param executor [Executor] what runs the nodes
      # @param issues [Issues] where the `rework` label a hand put on a
      #   node is lifted — as its rework pass dispatches, or when its PR
      #   is no rework's anymore (plans#128)
      # @param listener [Proc] told every event
      # @param driver [DriverIdentity] the identity this driver drives as,
      #   carried on every dispatch beside the requester (plans#139)
      # @param runner [String] the runner label a node's dispatch carries
      # @param watch_tick [Integer] the seconds a watching loop waits on
      #   the executor before it derives again, while something moves —
      #   the machine's `plan.watch_tick` setting; stretched up to
      #   IDLE_TICKS ticks while nothing does (dev#1222)
      # @param reach [Boolean] `--reach`: follow the subtree's blockers into other plans
      # @param model [String, nil] `--model`, passed to every node built
      # @param dry [Boolean] derive and report, start nothing
      # @param driver_run [String, nil] this driver's run URL; nil on a laptop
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
      # @param rework_rule [ReworkRule, nil] what governs the `rework`
      #   derivation (dev#1338): the cap and this driver's identity — a
      #   local driver's; nil derives no `rework`
      # @param rework_ledger [ReworkLedger, nil] where a rework pass is
      #   counted on its PR and the cap spent said — a local driver's,
      #   beside the rule; nil counts nothing
      # @param tick_lock [Proc] how a pass holds its plan (plans#139) — a
      #   local driver's runs it under the machine's lock on the plan;
      #   a driver whose relay serializes its ticks itself holds nothing
      # @param sender [String, nil] the login that sent the event ticking
      #   this driver (plans#121's ticks) — one fallback of a dispatch's
      #   requester (dev#1298), after the node's and its plan's human
      #   assignees and before the driver; nil for the long driver, which
      #   no event ticks
      # @param claim [Proc, nil] how a `reach` pass claims a blocker outside
      #   the subtree nobody drives, the moment it would start it
      #   (plans#139, *driving is claiming*) — the assignee write through
      #   the issues port; nil claims nothing, and such a blocker stays
      #   nobody's — a dry driver's, and a bare build's, which never
      #   leaves the subtree
      sig do
        params(
          graph_reader: GraphReader,
          executor: Executor,
          issues: Issues,
          listener: Listener,
          driver: DriverIdentity,
          runner: String,
          watch_tick: Integer,
          reach: T::Boolean,
          model: T.nilable(String),
          dry: T::Boolean,
          driver_run: T.nilable(String),
          clock: Clock,
          sleeper: Sleeper,
          paused: Paused,
          attended: T::Boolean,
          meter: ReadMeter,
          refresh: Refresh,
          wake: T.nilable(Wake),
          rework_rule: T.nilable(ReworkRule),
          rework_ledger: T.nilable(ReworkLedger),
          tick_lock: TickLock,
          sender: T.nilable(String),
          claim: T.nilable(Claim),
        ).void
      end
      def initialize(graph_reader:, executor:, issues:, listener:, driver:, runner:, watch_tick:, reach: false, model: nil,
        dry: false, driver_run: nil, clock: DEFAULT_CLOCK, sleeper: DEFAULT_SLEEPER, paused: DEFAULT_PAUSED, attended: false,
        meter: ReadMeter.new, refresh: DEFAULT_REFRESH, wake: nil, rework_rule: nil, rework_ledger: nil, tick_lock: DEFAULT_TICK_LOCK,
        sender: nil, claim: nil)
        @claim = claim
        @graph_reader = graph_reader
        @executor = executor
        @issues = issues
        @listener = listener
        @sender = sender
        @driver = driver
        @runner = runner
        @watch_tick = watch_tick
        @reach = reach
        @model = model
        @dry = dry
        @driver_run = driver_run
        @clock = clock
        @sleeper = sleeper
        @paused = paused
        @attended = attended
        @meter = meter
        @refresh = refresh
        @wake = wake
        @rework_rule = rework_rule
        @rework_ledger = rework_ledger
        @tick_lock = tick_lock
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
      # with the leaves it runs there and the leaves it waits on — a
      # blocker another identity drives is theirs to start (plans#139,
      # *driving is claiming*), so the build waits on it as on any
      # external blocker, naming them — what the CLI says before the
      # first pass, as information. Empty without `reach`: a bare build
      # never leaves the subtree.
      #
      # @param plan [IssueRef]
      # @return [Hash{IssueRef => Departure}] by the plan's root
      sig { params(plan: IssueRef).returns(T::Hash[IssueRef, Departure]) }
      def departures(plan)
        return {} unless @reach

        reach = @graph_reader.reach(plan)
        _runs, derivation = derive(reach)
        pending = upstream_leaves(reach).reject { |ref| derivation.satisfies_dependents?(ref) }
        pending.group_by { |ref| reach.plan_root_of(ref).ref }.transform_values do |refs|
          waits_on = refs.to_h { |ref| [ref, anothers_driver(reach, ref)] }.compact
          Departure.new(runs: refs - waits_on.keys, waits_on: waits_on)
        end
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
      # this pass. A hand's `rework` label (dev#1351) on a node whose PR
      # is no rework's anymore — a base, merged, gone — is lifted before
      # the states are said, and said itself; one on a 💥 or ❌ PR derives
      # the built node `rework`, startable. A node the rule derives
      # `rework` (dev#1338) is startable as a `ready` one is; one whose
      # cap the rule finds spent has the cap said on its PR, once, before
      # the states are said. The whole of it runs under the plan's tick
      # lock (plans#139): the read, the derivation and every dispatch, so
      # another driver of the plan on this relay reads the runs this pass
      # started.
      #
      # @param plan [IssueRef] the ref the build stands on
      # @return [Pass]
      # @raise [BlockedLeafError] a bare build of a leaf a blocker with no PR to stack on holds back
      # @raise [Store::UnreadableError] when the ref itself cannot be read
      sig { params(plan: IssueRef).returns(Pass) }
      def reconcile(plan)
        @tick_lock.call(plan, -> { one_pass(plan, focus: nil, refuse: true) })
      end

      # The plans an event reaches (plans#121): for an event of a node,
      # the root of its own plan chain and the root of every plan with a
      # node blocked by it or by a plan above it — read off the store
      # through the reader, never off the event; for a `Reconcile`,
      # every active plan of the repo — open, assigned to this driver's
      # identity, not held. Each root once, the node's own first.
      #
      # @param event [Event]
      # @return [Array<IssueRef>]
      # @raise [Store::UnreadableError] when the event's node, an ancestor or an open plan cannot be read
      sig { params(event: Event).returns(T::Array[IssueRef]) }
      def affected_plans(event)
        case event
        when Event::Reconcile then active_plans(event.owner_repo)
        when Event::NodeEvent then @graph_reader.reached_roots(event.node_ref)
        else T.absurd(event)
        end
      end

      # One event handled (plans#121): each affected plan passed over
      # under its tick lock — read, checked, derived whole — the states
      # said and the dispatches made confined to what the event could
      # have moved: the node, its plan chain and, transitively while
      # readiness changes, the nodes they block; every member under a
      # `Reconcile`. What is dispatched is what became ready, is unheld
      # and is driven by this identity, as on any pass; a node another
      # identity drives is derived and said, never started. Nothing is
      # kept between calls, and nothing of the event is believed beyond
      # the ref: the same event handled twice derives the node as
      # running the second time and dispatches once.
      #
      # @param event [Event]
      # @return [Handled] the pass over each affected plan
      # @raise [Store::UnreadableError] when the event's node or an affected plan cannot be read
      sig { params(event: Event).returns(Handled) }
      def handle(event)
        focus = event.is_a?(Event::NodeEvent) ? event.node_ref : nil
        passes = affected_plans(event).to_h do |plan|
          [plan, @tick_lock.call(plan, -> { one_pass(plan, focus: focus, refuse: false) })]
        end
        Handled.new(event: event, passes: passes)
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

      # One pass, the plan held (`reconcile`, `handle`): read, check,
      # derive, report, start what is ready, report what was started as
      # its run now is, say the cost, hand the reach to the refresh. The
      # whole reach is derived every time — the derivation is pure over
      # what the read loaded — and `focus` narrows what is said and
      # started to what an event at the node could have moved.
      #
      # @param plan [IssueRef] the ref the build stands on
      # @param focus [IssueRef, nil] the node an event named; nil says and starts every member
      # @param refuse [Boolean] whether a bare build of a blocked leaf is refused — a build's is, an event's pass reports it
      # @return [Pass]
      # @raise [BlockedLeafError] under `refuse`
      # @raise [Store::UnreadableError]
      sig { params(plan: IssueRef, focus: T.nilable(IssueRef), refuse: T::Boolean).returns(Pass) }
      def one_pass(plan, focus:, refuse:)
        @wake_mark = @wake&.call
        @meter.reset
        reach = @graph_reader.reach(plan)
        checks = say_checks(reach)
        runs, derivation = derive(reach)
        derived = derivation.call
        members = focus ? touched_by(reach, derivation, focus) : members_of(reach)
        refuse_blocked_leaf(reach, derived) if refuse
        paused = @paused.call
        say_paused(reach, paused)
        # A failing plan does not build until fixed: derived and said, nothing written or started.
        halted = paused || checks.any?(&:failure?)
        unless halted || @dry
          reach = drop_stale_reworks(reach, members)
          say_spent_reworks(reach, members, derived)
          reach, derived = claim_blockers(reach, runs, derived)
        end
        members.each { |ref| emit_state(reach, ref, derived.fetch(ref), runs[ref]) }
        ready = halted ? [] : scheduled(reach, members).select { |ref| startable?(ref, derived) }
        started = T.let({}, T::Hash[IssueRef, [Dispatch, T.nilable(Run)]])
        ready.each do |ref|
          reach, dispatch, run = start(reach, ref, rework: derived.fetch(ref).state == State::Rework)
          started[ref] = [dispatch, run]
        end
        report_started(reach, members, runs, derived, started.transform_values(&:last).compact)
        say_budget(reach)
        @refresh.call(reach)
        Pass.new(
          reach: reach, derived: derived, runs: runs, members: members, dispatched: started.values.map(&:first), paused: paused,
          checks: checks,
        )
      end

      # `graph --check` over the pass's reach, each finding said as a
      # `check` event before the pass's states — the run's findings
      # replace the last pass's on the stream whole, so a fixed one goes.
      #
      # @param reach [Reach]
      # @return [Array<Check>]
      sig { params(reach: Reach).returns(T::Array[Check]) }
      def say_checks(reach)
        checks = Checks.new(reach: reach).call
        checks.each { |check| emit(BuildEvent::CheckFinding.new(check: check, plan: reach.scope)) }
        checks
      end

      # The members an event at the node could have moved (plans#121):
      # the node itself, every node beneath it when it is a plan — a
      # hold, an assignee or a closure on a plan is read down to its
      # nodes — and the plans above it, derived from their nodes; then
      # each node one of those blocks, and on through every blocked node
      # that itself lets its dependents proceed, since the change may
      # have been the last thing they waited on. A node the reach never
      # loaded — one it has since lost, a sub-issue moved away — moves
      # every member. In the reach's order, so the states are said as a
      # whole pass says them.
      #
      # @param reach [Reach]
      # @param derivation [Derivation] the pass's, already called
      # @param focus [IssueRef] the event's node
      # @return [Array<IssueRef>]
      sig { params(reach: Reach, derivation: Derivation, focus: IssueRef).returns(T::Array[IssueRef]) }
      def touched_by(reach, derivation, focus)
        members = members_of(reach)
        return members unless reach.include?(focus)

        seeds = [*reach.lineage(focus).map(&:ref), *reach.descendants(focus)]
        touched = T.let(seeds.to_set, T::Set[IssueRef])
        frontier = seeds.dup
        until frontier.empty?
          ref = T.must(frontier.shift)
          reach.dependents(ref).each do |dependent|
            next unless touched.add?(dependent)

            frontier << dependent if derivation.satisfies_dependents?(dependent)
          end
        end
        members.select { |ref| touched.include?(ref) }
      end

      # The active plans of a repo for this identity (plans#121): every
      # open plan assigned to it and not held — what a `Reconcile`
      # derives whole. A plan another identity drives is theirs to
      # reconcile; a held one waits for a hand.
      #
      # @param owner_repo [String] "owner/repo"
      # @return [Array<IssueRef>]
      # @raise [Store::UnreadableError] when an open plan cannot be read
      sig { params(owner_repo: String).returns(T::Array[IssueRef]) }
      def active_plans(owner_repo)
        @graph_reader.open_roots(owner_repo)
          .select { |root| !root.held? && DriverIdentity.among(root.assignees) == @driver }
          .map(&:ref)
      end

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
      # left to GitHub, under `continuing` alone. The ready leaves this
      # driver does not drive — another identity's, or nobody's — are
      # counted as `driven_by` (plans#139): the driver is a column, not
      # a state, so the count is a filter over the ready leaves, never
      # a state of theirs.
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
          plan: pass.reach.scope, states: pass.states, driven_by: left_to_others(pass), stopped: stopped, continuing: continuing,
          worktrees: pass.worktrees, logs: pass.logs, error: error&.message,
        )
      end

      # The ready leaves among a pass's members this driver does not
      # drive: what the scope holds for another identity, or for nobody.
      #
      # @param pass [Pass]
      # @return [Array<IssueRef>]
      sig { params(pass: Pass).returns(T::Array[IssueRef]) }
      def left_to_others(pass)
        pass.reach.leaves(pass.members).select { |ref| pass.state(ref) == State::Ready && pass.reach.driver_of(ref) != @driver }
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
        emit(BuildEvent::NodeState.new(node: reach.node(ref), derived: derived, run: run, external: reach.external?(ref), driver: reach.driver_of(ref)))
      end

      # The nodes this pass started, derived again over the runs the
      # executor answered for them: `running` for a pass in this process,
      # `queued` or `running` for one dispatched — and with them every
      # plan in the reach the start moved, a sub-plan reading `running`
      # off its leaf the pass it starts (plans#139): the one stream is
      # what the board reads, so a row never lags the leaf under it.
      # Nothing under `dry`, which starts nothing and so has no run to say.
      #
      # @param reach [Reach]
      # @param members [Array<IssueRef>] the nodes the pass says a state for
      # @param runs [Hash{IssueRef => Run}] the runs the pass derived from
      # @param derived [Hash{IssueRef => Derivation::Derived}] the pass's derivation before the starts
      # @param started [Hash{IssueRef => Run}] each started node's run
      # @return [void]
      sig do
        params(
          reach: Reach, members: T::Array[IssueRef], runs: T::Hash[IssueRef, Run], derived: T::Hash[IssueRef, Derivation::Derived],
          started: T::Hash[IssueRef, Run],
        ).void
      end
      def report_started(reach, members, runs, derived, started)
        return if started.empty?

        derivation = derivation_of(reach, runs.merge(started))
        started.each { |ref, run| emit_state(reach, ref, derivation.of(ref), run) }
        moved_plans = members.select { |ref| reach.node(ref).plan? && derivation.of(ref).state != derived.fetch(ref).state }
        moved_plans.each { |ref| emit_state(reach, ref, derivation.of(ref), nil) }
      end

      # The executor's runs and the derivation over them. The executor is
      # asked about every leaf the reach loaded and no plan: a run is a
      # pass's, and a plan has none (plans#139) — the plan being driven
      # least of all, whose run on the forge is this driver's own and
      # would keep it watching itself.
      #
      # @param reach [Reach]
      # @return [Array(Hash{IssueRef => Run}, Derivation)] the runs and the
      #   derivation over them, every loaded node derived
      sig { params(reach: Reach).returns([T::Hash[IssueRef, Run], Derivation]) }
      def derive(reach)
        runs = @executor.status(reach.leaves)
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
        Derivation.new(reach: reach, runs: runs, placeholders: placeholders.map(&:ref).to_set, rework: @rework_rule)
      end

      # @param reach [Reach]
      # @return [Array<IssueRef>] the subtree (a plan's own root excepted)
      #   then, under `reach`, the upstream, in the reach's order — the
      #   reach's own rule, which a board over the record shares
      sig { params(reach: Reach).returns(T::Array[IssueRef]) }
      def members_of(reach)
        reach.members(upstream: @reach)
      end

      # What this driver starts (plans#139, *one driver per tree*, *the
      # driver is the assignee*): every leaf among the members whose
      # driver is this identity — the leaf itself, or every leaf under the
      # plan at any depth, and under `reach` every upstream leaf the reach
      # followed. A leaf another identity drives, or nobody does, derives
      # as any leaf does — `ready` when it is — and is a row whose driver
      # column names them, never a dispatch (dev#1295): the driver is a
      # filter over the ready leaves, not a state of theirs. A sub-plan
      # is a member and a row, derived from its nodes, and never started.
      #
      # @param reach [Reach]
      # @param members [Array<IssueRef>] the pass's members — every one, or what an event touched
      # @return [Array<IssueRef>]
      sig { params(reach: Reach, members: T::Array[IssueRef]).returns(T::Array[IssueRef]) }
      def scheduled(reach, members)
        reach.leaves(members).select { |ref| reach.driver_of(ref) == @driver }
      end

      # The upstream leaves this driver starts under `reach`: what the
      # reach followed out of the subtree, a sub-plan blocker through its
      # nodes.
      #
      # @param reach [Reach]
      # @return [Array<IssueRef>]
      sig { params(reach: Reach).returns(T::Array[IssueRef]) }
      def upstream_leaves(reach)
        reach.leaves(reach.nodes.keys.select { |ref| reach.upstream.include?(ref) })
      end

      # Each blocker outside the subtree the pass would start and nobody
      # drives, claimed for this identity at that moment (plans#139,
      # *driving is claiming*): the ready leaf with no driver assigned
      # through the claim, the assignees read back onto the reach, and
      # the pass derived again over it, so the states said and the starts
      # made read the claim. A readback that names another relay leaves
      # the leaf theirs: their login in its driver column, never started
      # here. Nothing without a claim to make (a dry driver), under a
      # bare build (which never leaves the subtree), or with nothing to
      # claim.
      #
      # @param reach [Reach]
      # @param runs [Hash{IssueRef => Run}]
      # @param derived [Hash{IssueRef => Derivation::Derived}] the pass's derivation before the claims
      # @return [Array(Reach, Hash{IssueRef => Derivation::Derived})] the reach and derivation after them
      # @raise [Issues::Error] the store's refusal of a claim, or a readback without the login
      sig do
        params(reach: Reach, runs: T::Hash[IssueRef, Run], derived: T::Hash[IssueRef, Derivation::Derived])
          .returns([Reach, T::Hash[IssueRef, Derivation::Derived]])
      end
      def claim_blockers(reach, runs, derived)
        claim = @claim
        return [reach, derived] if claim.nil? || !@reach

        unowned = upstream_leaves(reach).select { |ref| derived.fetch(ref).state == State::Ready && reach.driver_of(ref).nil? }
        return [reach, derived] if unowned.empty?

        claimed = unowned.reduce(reach) { |graph, ref| graph.with_node(graph.node(ref).with_assignees(claim.call(ref, @driver))) }
        [claimed, derivation_of(claimed, runs).call]
      end

      # Whose a leaf is when not this driver's (plans#139, *driving is
      # claiming*): the identity driving it, for a leaf the build waits
      # on; nil for a leaf this identity drives or nobody does — the
      # build's own to start, or to claim as it starts it.
      #
      # @param reach [Reach]
      # @param ref [IssueRef] a leaf
      # @return [DriverIdentity, nil]
      sig { params(reach: Reach, ref: IssueRef).returns(T.nilable(DriverIdentity)) }
      def anothers_driver(reach, ref)
        driver = reach.driver_of(ref)
        driver == @driver ? nil : driver
      end

      # Startable — the state alone, read from no record: `ready`, or
      # `rework`. A leaf whose pass succeeded and whose mark the store
      # has yet to show derives `unmarked`, not ready, so nothing of a
      # run's outcome is read here (dev#1291). `rework` is the
      # derivation's word that the PR is 💥/❌ with no pass of the node
      # in flight and either the hand's label on the node (plans#128) or
      # the rule's judgement (dev#1338); a pass that pushed moves the
      # PR's standing off 💥/❌ before the next read.
      #
      # @param ref [IssueRef]
      # @param derived [Hash{IssueRef => Derivation::Derived}]
      # @return [Boolean]
      sig { params(ref: IssueRef, derived: T::Hash[IssueRef, Derivation::Derived]).returns(T::Boolean) }
      def startable?(ref, derived)
        derived.fetch(ref).state.startable?
      end

      # Whether a rework pass mends the node as it stands: an open PR
      # that is 💥 conflicting or ❌ red. A base, a merged PR, a node
      # with none is no rework's.
      #
      # @param node [Node]
      # @return [Boolean]
      sig { params(node: Node).returns(T::Boolean) }
      def reworkable?(node)
        pull_request = node.pull_request
        !pull_request.nil? && !pull_request.merged? && pull_request.standing.reworkable?
      end

      # The cap spent on a PR said there (dev#1338): for each node this
      # driver starts whose verdict is `spent` and whose count comment
      # does not say so yet, the ledger edits the comment to name the
      # last failure — once, the marker keeping the next pass from
      # writing it again. Nothing without a ledger.
      #
      # @param reach [Reach]
      # @param members [Array<IssueRef>] the pass's members
      # @param derived [Hash{IssueRef => Derivation::Derived}]
      # @return [void]
      sig { params(reach: Reach, members: T::Array[IssueRef], derived: T::Hash[IssueRef, Derivation::Derived]).void }
      def say_spent_reworks(reach, members, derived)
        ledger = @rework_ledger
        return if ledger.nil?

        scheduled(reach, members).each do |ref|
          verdict = derived.fetch(ref).rework
          next unless verdict&.spent?

          pull_request = T.must(reach.node(ref).pull_request)
          next if pull_request.rework&.spent?

          ledger.spend(pull_request, node: ref, cap: verdict.cap)
        end
      end

      # One more rework pass counted on the node's PR (dev#1338), before
      # the pass dispatches: the count is GitHub's before the work is.
      # Nothing without a ledger and a rule.
      #
      # @param node [Node] the leaf whose rework pass is about to dispatch
      # @return [void]
      sig { params(node: Node).void }
      def count_rework(node)
        ledger = @rework_ledger
        rule = @rework_rule
        pull_request = node.pull_request
        return if ledger.nil? || rule.nil? || pull_request.nil?

        ledger.count(pull_request, node: node.ref, cap: rule.cap)
      end

      # The `rework` labels this driver's nodes carry that no rework
      # mends anymore (plans#128) — the PR became a base, merged or went
      # since the ask — lifted undispatched and said: one ask is one
      # pass or none, never a pass on a PR nobody needs reworked. The
      # reach comes back reading each such node as the store now would,
      # so the pass's `state` events say the node carries no ask.
      #
      # @param reach [Reach]
      # @param members [Array<IssueRef>] the pass's members
      # @return [Reach] the reach, its lifted nodes re-read
      # @raise [ReworkLabelError] a label still on a node after the lift
      sig { params(reach: Reach, members: T::Array[IssueRef]).returns(Reach) }
      def drop_stale_reworks(reach, members)
        scheduled(reach, members).reduce(reach) do |current, ref|
          node = current.node(ref)
          next current unless node.rework_requested? && !reworkable?(node)

          lifted = lift_rework_label(node)
          emit(BuildEvent::ReworkDropped.new(node: lifted))
          current.with_node(lifted)
        end
      end

      # The `rework` label lifted off a node (plans#128), as `resume`
      # lifts a mark: removed through the issues port, the labels read
      # back the verdict. A port that refuses the removal — the label
      # already gone under a second driver's lift — is answered by a
      # read of the labels instead, said nothing of: the readback judges
      # it as it judges a removal that answered.
      #
      # @param node [Node] a node carrying the label
      # @return [Node] the node as its labels now read
      # @raise [ReworkLabelError] the label still on the node after the lift
      # @raise [Issues::Error] the port's refusal of the readback
      sig { params(node: Node).returns(Node) }
      def lift_rework_label(node)
        labels =
          begin
            @issues.remove_label(node.ref, Node::REWORK_LABEL)
          rescue Issues::Error
            @issues.labels(node.ref)
          end
        raise ReworkLabelError, "#{node.ref} still carries `#{Node::REWORK_LABEL}` after the driver lifted it" if labels.include?(Node::REWORK_LABEL)

        node.with_labels(labels)
      end

      # A bare build of a leaf is the leaf on its blockers' open PRs: a
      # blocker with none is refused naming it and the selection that
      # builds it first — a `reach` build runs the blocker instead. A
      # blocker that is built but whose PR is no base (conflicting, red;
      # dev#1180) is refused naming the PR: no selection mends it — a
      # rework does, the driver's own under its rule (dev#1338) or the
      # one a hand asked with the `rework` label, never a fresh pass of
      # the leaf (`startable?`; plans#128).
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
          if state.waits_on.all? { |wait| (blocker = derived[wait.ref]) && [State::Built, State::Rework].include?(blocker.state) }
            "a blocker whose PR is no base until it merges cleanly and green"
          else
            "a blocker with no PR to stack on; `--reach` builds it first"
          end
        raise BlockedLeafError, "#{root} is #{state.reason(from: root.owner_repo)} — #{remedy}"
      end

      # Start one ready leaf's pass through the executor and say so. A
      # rework is counted on its PR before it dispatches (dev#1338), and
      # the hand's label, when the node carries it, is lifted before the
      # executor is called (plans#128): one ask is one pass, and a second
      # driver of the node reads the label gone. A dry run dispatches
      # nothing and so counts and lifts nothing.
      #
      # @param reach [Reach]
      # @param ref [IssueRef]
      # @param rework [Boolean] whether the pass reworks the node's PR
      # @return [Array(Reach, Dispatch, Run | nil)] the reach — the node
      #   re-read when its label was lifted, so what the pass says of it
      #   after reads as the store now would — the dispatch, and the run
      #   the executor answered; no run under `dry`
      # @raise [ReworkLabelError] the label still on the node after the lift
      sig { params(reach: Reach, ref: IssueRef, rework: T::Boolean).returns([Reach, Dispatch, T.nilable(Run)]) }
      def start(reach, ref, rework:)
        node = reach.node(ref)
        dispatch = dispatch_of(reach, node, rework: rework)
        if rework && !@dry
          count_rework(node)
          reach = reach.with_node(lift_rework_label(node)) if node.rework_requested?
        end
        run = @dry ? nil : @executor.dispatch(dispatch)
        emit(BuildEvent::Dispatched.new(dispatch: dispatch, run: run, dry: @dry))
        [reach, dispatch, run]
      end

      # @param reach [Reach]
      # @param node [Node] a leaf: `scheduled` never names a plan
      # @param rework [Boolean] whether the pass reworks the node's PR
      # @return [Dispatch] the node's pass, on its blockers' open PRs, for
      #   the plan it is a node of — a leaf standing alone for itself —
      #   carrying the identity this driver drives as and the requester
      #   the reach derives for the node (dev#1298)
      sig { params(reach: Reach, node: Node, rework: T::Boolean).returns(Dispatch) }
      def dispatch_of(reach, node, rework:)
        Dispatch.new(
          plan: node.parent || node.ref, node: node.ref, bases: bases_of(reach, node), requester: requester_of(reach, node), driver: @driver,
          id: Dispatch.mint_id, model: @model, driver_run: @driver_run, runner: @runner, title: node.title, rework: rework,
        )
      end

      # Who the node's pass is for, by the reach's one rule with this
      # driver's sender as the rule's third fallback. A leaf this driver
      # schedules is one it drives (`scheduled`), so the rule's last
      # fallback — the driver — always names someone; the identity is
      # spelled here once more so the answer is total by type.
      #
      # @param reach [Reach]
      # @param node [Node]
      # @return [Requester]
      sig { params(reach: Reach, node: Node).returns(Requester) }
      def requester_of(reach, node)
        reach.requester_of(node.ref, sender: @sender) || Requester.new(logins: [@driver.login])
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
