# typed: strict
# frozen_string_literal: true

require "set"
require_relative "closure"
require_relative "driver_identity"
require_relative "issue_ref"
require_relative "node"
require_relative "reach"
require_relative "rework_rule"
require_relative "run"
require_relative "state"

module Dev
  module Plan
    # Every node's state, as a pure function of what the ports returned:
    # the marks the store read (closure, PR, labels, edges) and the runs
    # the executor knows (plans#104, *the driver holds nothing GitHub does
    # not*). Nothing is stored; a restarted driver derives the same answer.
    #
    # A leaf's state, first rule that holds: closed as completed or PR
    # merged → done; closed as not planned → no changes; an open PR →
    # built — or `rework` when the PR is 💥 or ❌ and a hand asked it,
    # the `rework` label on the node (plans#128, *a hand's request is the
    # `rework` label*): every driver of the plan reads it, and the one
    # that dispatches the pass lifts it — or, under a rework rule
    # (dev#1338), `rework` when nothing holds or fails the node, the last
    # commit on its branch is the driver's own and the passes spent are
    # under the cap: the driver's next pass reworks it; the cap spent, or
    # a commit by anyone else, leaves it `built` with the verdict as its
    # reason (*cap spent*, *taken by*) — then a run in progress / queued → running / queued; the `held`
    # label on it or its plan's root → held; the `failed` label on it
    # (plans#133, *the failure is a mark on the node*) or a run that
    # failed without exiting / exited busy → failed / busy; a run that
    # succeeded → unmarked, the pass's mark — a PR, a completed closure —
    # not yet read, so the leaf is not started again in the gap
    # (dev#1291); a blocker that is not done,
    # not built, not closed as not planned → blocked, naming each; the
    # `manual` label → manual; a repo the executor cannot run →
    # placeholder; then, under an identity, a leaf whose driver is not
    # the identity → driven-by, the driver its reason — another login's,
    # or nobody's when no node up to the root has a driving assignee
    # (plans#139, *the driver is the assignee*; dev#1295) — so no relay
    # starts a node it does not drive; else ready. A sub-plan derives
    # from its nodes: done when all are finished, else the hold, the
    # `failed` label, its blockers, then what its nodes are doing —
    # running, queued, failed, busy, built (every node built or
    # finished), ready when a leaf under it is, driven-by when one is
    # and none is ready, else ready. A sub-plan has no run of its own
    # to read (plans#139, *one driver per tree*): the one driver drives
    # its leaves, and the sub-plan's row is the sum of theirs.
    #
    # The identity is the relay's (`DriverIdentity`): what `build` and
    # `open` derive as. Without one — `graph`, a pass's preflight, a
    # board's readback — the driver rule is not applied: there is no
    # relay to be another's, and the states read as the marks alone say.
    #
    # Whether a blocker lets its dependents proceed is this derivation's
    # rule too (`satisfies_dependents?`, dev#1180): a finished blocker
    # does; a `built` one only through a PR that is a base — mergeable,
    # checks green, no workflow patch awaiting its push (dev#1181) — and
    # a built sub-plan through every node's. A built node whose PR
    # conflicts, is red or carries `workflows-patch` is no base: the PR
    # is the dependent's wait, named in its reason; the node stays
    # `built`, or reads `rework` under the hand's label or a rule that
    # has the driver rework it (dev#1338) — either way no state of the
    # PR's. A PR merged with
    # the label still on is `done` with a caveat on its row: the patch
    # never reached the tree.
    class Derivation
      extend T::Sig

      # One blocker a node waits on, and why it is not yet a base.
      class Wait
        extend T::Sig

        sig { returns(IssueRef) }
        attr_reader :ref

        # @return [String] the blocker's state, or the hold's source
        sig { returns(String) }
        attr_reader :why

        sig { params(ref: IssueRef, why: String).void }
        def initialize(ref:, why:)
          @ref = ref
          @why = why
        end
      end

      # A node's derived state with what explains it: the hold's source
      # for `held`, the blockers for `blocked`, the caveat for a `done`
      # that merged with its workflow patch unapplied.
      class Derived
        extend T::Sig

        # The hold is the node's own label.
        OWN_HOLD = "held"
        # The hold is the label on the node's plan root.
        PLAN_HOLD = "held by its plan"
        # A blocker the store could not read.
        UNREADABLE = "cannot be read"
        # A blocker that, through its own blockers, waits on this node.
        CYCLE = "in a blocked_by cycle"
        # The PR merged while `workflows-patch` was still on it: the
        # workflow diff in the pass's comment never reached the tree
        # (dev#1181). The wall held; the work is not whole.
        PATCH_UNAPPLIED = "merged with its workflow patch unapplied"
        # The leaf's pass succeeded and left its mark on GitHub, which
        # the store has yet to show (dev#1291): the reason of `unmarked`.
        UNSEEN_MARK = "its pass succeeded — the PR or completed closure it left is not yet read"
        # No node from this one up to its root has a driving assignee
        # (plans#139, dev#1295): the reason of a `driven-by` nobody drives.
        NO_DRIVER = "no driver — not driven until one is assigned"
        # A hand asked the rework — the `rework` label on the node: the
        # reason of a `rework` the label derives.
        REWORK_ASKED = "rework asked"

        sig { returns(State) }
        attr_reader :state

        # @return [DriverIdentity, nil] for a `driven-by` node, the
        #   identity that drives it; nil when nobody does
        sig { returns(T.nilable(DriverIdentity)) }
        attr_reader :driver

        # @return [String, nil] OWN_HOLD or PLAN_HOLD for a held node
        sig { returns(T.nilable(String)) }
        attr_reader :hold

        # @return [Array<Wait>] what a blocked node waits on, in edge order
        sig { returns(T::Array[Wait]) }
        attr_reader :waits_on

        # @return [String, nil] PATCH_UNAPPLIED for a done node whose merged PR still carries the label
        sig { returns(T.nilable(String)) }
        attr_reader :caveat

        # @return [ReworkRule::Verdict, nil] the rework rule's verdict on
        #   a built node's 💥/❌ PR (dev#1338): due — the node is `rework`
        #   — or why it stays `built`; nil for any other node
        sig { returns(T.nilable(ReworkRule::Verdict)) }
        attr_reader :rework

        # @return [Boolean] whether a hand asked the rework — the `rework`
        #   label on the node — the one reason a `rework` needs no verdict
        sig { returns(T::Boolean) }
        attr_reader :asked

        sig do
          params(
            state: State, hold: T.nilable(String), waits_on: T::Array[Wait], caveat: T.nilable(String), rework: T.nilable(ReworkRule::Verdict),
            driver: T.nilable(DriverIdentity), asked: T::Boolean,
          ).void
        end
        def initialize(state:, hold: nil, waits_on: [], caveat: nil, rework: nil, driver: nil, asked: false)
          @state = state
          @hold = hold
          @waits_on = waits_on
          @caveat = caveat
          @rework = rework
          @driver = driver
          @asked = asked
        end

        # The reason in words: `held by its plan`, `blocked by a (held by
        # its plan), b (ready)` — refs spelled from `from` when given —
        # the unmarked leaf's unseen mark, the driven-by node's driver
        # (`driven by `login``, the login in backticks as the marks write
        # it; `no driver — …` when nobody drives it), the hand's ask
        # (`rework asked`), the rework verdict (`rework 1 of 3 — PR ❌
        # red`, `rework cap spent — 3 of 3, PR still ❌ red`, `taken by
        # `login``), or the done node's caveat.
        #
        # @param from [String, nil] "owner/repo" to shorten refs against
        # @return [String, nil] nil when the state needs no reason
        sig { params(from: T.nilable(String)).returns(T.nilable(String)) }
        def reason(from: nil)
          return hold if hold
          return UNSEEN_MARK if state == State::Unmarked
          return driven_by_reason if state == State::DrivenBy
          return REWORK_ASKED if asked

          verdict = rework
          return verdict.reason if verdict
          return caveat if waits_on.empty?

          "blocked by " + waits_on.map { |wait| "#{from ? wait.ref.relative_to(from) : wait.ref} (#{wait.why})" }.join(", ")
        end

        private

        # @return [String] who drives the node, or that nobody does
        sig { returns(String) }
        def driven_by_reason
          identity = driver
          identity ? "driven by `#{identity.login}`" : NO_DRIVER
        end
      end

      # @param reach [Reach] the graph, every plan it touches loaded
      # @param runs [Hash{IssueRef => Run}] each node's latest run, from the executor
      # @param placeholders [Set<IssueRef>] the nodes whose repo the executor
      #   cannot run — its verdict, not the store's
      # @param rework [ReworkRule, nil] what governs `rework` (dev#1338):
      #   the driver's cap and identity; nil derives no `rework` — a
      #   built node on a 💥/❌ PR stays `built`, as for `graph` and for
      #   a driver whose passes are not this machine's
      # @param identity [DriverIdentity, nil] the relay deriving (dev#1295):
      #   a ready leaf another identity drives, or nobody does, derives
      #   `driven-by`; nil applies no driver rule — `graph`, a pass's
      #   preflight and the board read the marks alone
      sig do
        params(
          reach: Reach, runs: T::Hash[IssueRef, Run], placeholders: T::Set[IssueRef], rework: T.nilable(ReworkRule),
          identity: T.nilable(DriverIdentity),
        ).void
      end
      def initialize(reach:, runs: {}, placeholders: Set.new, rework: nil, identity: nil)
        @reach = reach
        @runs = runs
        @placeholders = placeholders
        @rework = rework
        @identity = identity
        @derived = T.let({}, T::Hash[IssueRef, Derived])
        @visiting = T.let(Set.new, T::Set[IssueRef])
      end

      # @return [Hash{IssueRef => Derived}] every loaded node's state
      sig { returns(T::Hash[IssueRef, Derived]) }
      def call
        @reach.nodes.each_key { |ref| of(ref) }
        @derived
      end

      # @param ref [IssueRef] a loaded node
      # @return [Derived]
      sig { params(ref: IssueRef).returns(Derived) }
      def of(ref)
        @derived[ref] ||= begin
          @visiting << ref
          node = @reach.node(ref)
          plan = @reach.plans[ref]
          derived = node.plan? && plan ? of_sub_plan(node, plan) : of_leaf(node)
          @visiting.delete(ref)
          derived
        end
      end

      # Whether a node lets its dependents proceed: finished work, or a
      # `built` node whose open PR is a base to stack on — and for a built
      # sub-plan, every node's (plans#104, *the driver is readiness-driven*;
      # dev#1180, *a conflicting or red PR is no base*).
      #
      # @param ref [IssueRef] a loaded node
      # @return [Boolean]
      sig { params(ref: IssueRef).returns(T::Boolean) }
      def satisfies_dependents?(ref)
        state = of(ref).state
        return true if state.finished?
        return false unless state == State::Built

        node = @reach.node(ref)
        plan = @reach.plans[ref]
        return plan.nodes.all? { |child| satisfies_dependents?(child.ref) } if node.plan? && plan

        pull_request = node.pull_request
        pull_request ? pull_request.base? : false
      end

      private

      sig { params(node: Node).returns(Derived) }
      def of_leaf(node)
        finished = finished_state(node)
        return finished if finished

        pull_request = node.pull_request
        return built_state(node, pull_request) if pull_request

        run = @runs[node.ref]
        return Derived.new(state: State::Running) if run&.status == Run::Status::InProgress
        return Derived.new(state: State::Queued) if run&.status == Run::Status::Queued

        hold = hold_of(node)
        return Derived.new(state: State::Held, hold: hold) if hold
        return Derived.new(state: State::Failed) if failed?(node, run)
        return Derived.new(state: State::Busy) if run&.outcome == Run::Outcome::Busy
        return Derived.new(state: State::Unmarked) if run&.outcome == Run::Outcome::Success

        waits = waits_of(node)
        return Derived.new(state: State::Blocked, waits_on: waits) unless waits.empty?
        return Derived.new(state: State::Manual) if node.manual?
        return Derived.new(state: State::Placeholder) if @placeholders.include?(node.ref)

        driven_by_another(node) || Derived.new(state: State::Ready)
      end

      # Under an identity, a leaf it does not drive (plans#139, *the
      # driver is the assignee*): the driver is another login's — a
      # developer's laptop, or the build user's while this relay is a
      # developer's — or nobody's, a tree no one was handed. Without an
      # identity there is no relay to be another's, and no leaf is.
      #
      # @param node [Node] a leaf that would otherwise be ready
      # @return [Derived, nil] nil when the identity drives the leaf, or no rule applies
      sig { params(node: Node).returns(T.nilable(Derived)) }
      def driven_by_another(node)
        identity = @identity
        return nil if identity.nil?

        driver = @reach.driver_of(node.ref)
        return nil if driver == identity

        Derived.new(state: State::DrivenBy, driver: driver)
      end

      # A node on an open PR: `built`, or on a 💥/❌ PR `rework` when a
      # hand asked it — the `rework` label, read ahead of any rule: the
      # hand is the reset, whatever the cap, the hold or the `failed`
      # mark says — else under a rework rule (dev#1338) the rule's
      # verdict — `rework` when due, `built` with the verdict as its
      # reason when the cap is spent or a hand's commit took the PR. A
      # run in flight on a 💥/❌ PR is a rework pass whoever dispatched
      # it — the label's driver lifted the label as it did, and a driver
      # without the rule dispatches the label's passes — so it is the
      # run's state, as any node's, under a rule or none. A node the hold
      # or the `failed` label marks is no rule's rework: the hold is a
      # human's "not now", the label a pass's failure `resume` lifts — it
      # stays `built`, the PR a row under it.
      #
      # @param node [Node]
      # @param pull_request [PullRequest] its open PR
      # @return [Derived]
      sig { params(node: Node, pull_request: PullRequest).returns(Derived) }
      def built_state(node, pull_request)
        return Derived.new(state: State::Built) unless pull_request.standing.reworkable?

        run = @runs[node.ref]
        return Derived.new(state: State::Running) if run&.status == Run::Status::InProgress
        return Derived.new(state: State::Queued) if run&.status == Run::Status::Queued
        return Derived.new(state: State::Rework, asked: true) if node.rework_requested?

        rule = @rework
        return Derived.new(state: State::Built) if rule.nil? || hold_of(node) || node.failed?

        verdict = rule.verdict(pull_request)
        Derived.new(state: verdict.due? ? State::Rework : State::Built, rework: verdict)
      end

      sig { params(node: Node, plan: Plan).returns(Derived) }
      def of_sub_plan(node, plan)
        finished = finished_state(node)
        return finished if finished

        children = plan.nodes.map { |child| of(child.ref) }
        return Derived.new(state: State::Done) if children.all? { |child| child.state.finished? }

        hold = hold_of(node)
        return Derived.new(state: State::Held, hold: hold) if hold
        # A sub-plan is never run, so the label is the one failure it can carry.
        return Derived.new(state: State::Failed) if node.failed?

        waits = waits_of(node)
        return Derived.new(state: State::Blocked, waits_on: waits) unless waits.empty?

        progress_of(children)
      end

      # The label the pass wrote is the failure; the run record's outcome
      # stands for a pass that died before it could write one — killed,
      # or gone with its driver — and for a run elsewhere, which says
      # nothing of how its pass ended. A pass that exited wrote its label
      # or never had one to write, so its record does not fail a node
      # `resume` lifted (dev#1240).
      #
      # @param node [Node]
      # @param run [Run, nil] the node's latest run
      # @return [Boolean]
      sig { params(node: Node, run: T.nilable(Run)).returns(T::Boolean) }
      def failed?(node, run)
        return true if node.failed?
        return false if run.nil? || run.exited?

        run.outcome == Run::Outcome::Failure
      end

      # @param node [Node]
      # @return [Derived, nil] done or no changes, by closure or merge — a
      #   merge under `workflows-patch` is done with the caveat on the row
      sig { params(node: Node).returns(T.nilable(Derived)) }
      def finished_state(node)
        pull_request = node.pull_request
        if node.closure == Closure::Completed || pull_request&.merged?
          caveat = pull_request&.merged? && pull_request.workflows_patch? ? Derived::PATCH_UNAPPLIED : nil
          return Derived.new(state: State::Done, caveat: caveat)
        end
        return Derived.new(state: State::NoChanges) if node.closure == Closure::NotPlanned

        nil
      end

      # What a sub-plan's nodes are doing, once nothing holds or blocks it.
      # A sub-plan with a ready leaf is ready — this relay has work under
      # it; one whose only startable leaves another drives is driven-by,
      # carrying the first such leaf's driver: under *one driver per
      # tree* they share it.
      #
      # @param children [Array<Derived>] its nodes, derived
      # @return [Derived]
      sig { params(children: T::Array[Derived]).returns(Derived) }
      def progress_of(children)
        states = children.map(&:state)
        return Derived.new(state: State::Running) if states.include?(State::Running)
        return Derived.new(state: State::Queued) if states.include?(State::Queued)
        return Derived.new(state: State::Failed) if states.include?(State::Failed)
        return Derived.new(state: State::Busy) if states.include?(State::Busy)
        # A node due a rework (dev#1338) reads on the sub-plan's row as a
        # running one does: the one driver of the tree reworks it (plans#139).
        return Derived.new(state: State::Rework) if states.include?(State::Rework)
        return Derived.new(state: State::Built) if states.all? { |state| state.finished? || state == State::Built }
        return Derived.new(state: State::Ready) if states.include?(State::Ready)

        driven = children.find { |child| child.state == State::DrivenBy }
        return Derived.new(state: State::DrivenBy, driver: driven.driver) if driven

        Derived.new(state: State::Ready)
      end

      # @param node [Node]
      # @return [String, nil] the hold's source, nil when nothing holds the node
      sig { params(node: Node).returns(T.nilable(String)) }
      def hold_of(node)
        return Derived::OWN_HOLD if node.held?
        return Derived::PLAN_HOLD if @reach.plan_root_of(node.ref).held?

        nil
      end

      # @param node [Node]
      # @return [Array<Wait>] the blockers that are not yet a base
      sig { params(node: Node).returns(T::Array[Wait]) }
      def waits_of(node)
        node.blocked_by.filter_map do |blocker|
          if !@reach.include?(blocker)
            Wait.new(ref: blocker, why: Derived::UNREADABLE)
          elsif @visiting.include?(blocker)
            Wait.new(ref: blocker, why: Derived::CYCLE)
          else
            Wait.new(ref: blocker, why: holdup_of(blocker)) unless satisfies_dependents?(blocker)
          end
        end
      end

      # Why a loaded blocker is not yet a base: its hold, its state, or —
      # built, or due a rework of its PR — what its PR waits on with the
      # PR's page, so the reason names the PR a hand must mend
      # (dev#1180). A built sub-plan's is the first node's that is not a
      # base.
      #
      # @param ref [IssueRef] a loaded blocker that does not satisfy its dependents
      # @return [String]
      sig { params(ref: IssueRef).returns(String) }
      def holdup_of(ref)
        derived = of(ref)
        state = derived.state
        return derived.hold || state.serialize unless [State::Built, State::Rework].include?(state)

        node = @reach.node(ref)
        plan = @reach.plans[ref]
        if node.plan? && plan
          child = T.must(plan.nodes.find { |candidate| !satisfies_dependents?(candidate.ref) })
          "#{state.serialize}, #{child.ref}: #{holdup_of(child.ref)}"
        else
          pull_request = T.must(node.pull_request)
          "#{state.serialize}, PR #{pull_request.holdups.join(" and ")} — #{pull_request.url}"
        end
      end
    end
  end
end
