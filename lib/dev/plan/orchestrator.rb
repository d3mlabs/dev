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
require_relative "reach"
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
    # plans#121 runs once per event: reconcile, wait for a run to finish,
    # reconcile again while something is left to run, then the tally.
    #
    # What a pass schedules is the ref's own nodes — a leaf itself, a
    # plan's direct nodes — plus, unless `subtree`, every upstream blocker
    # the reach followed, a sub-plan blocker as a driver. A sub-plan's
    # descendants are derived and reported on every pass, never scheduled
    # here: its driver schedules them. A held node is never started and
    # never lifted; a node whose repo the executor cannot run is a
    # placeholder; a manual node waits for a human.
    class Orchestrator
      extend T::Sig

      # `--subtree` on a leaf whose blocker has no PR to stack on: the leaf
      # is the one node on its blockers' open PRs, so there is nothing to
      # stand it on until the blocker is built.
      class BlockedLeafError < RuntimeError; end

      # What the stream is told: one callable per event.
      Listener = T.type_alias { T.proc.params(event: BuildEvent).void }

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
        #   subtree (a plan's root excepted) and, unless `subtree`, the upstream
        sig { returns(T::Array[IssueRef]) }
        attr_reader :members

        # @return [Array<Dispatch>] what this pass started (or, dry, would have)
        sig { returns(T::Array[Dispatch]) }
        attr_reader :dispatched

        sig do
          params(
            reach: Reach,
            derived: T::Hash[IssueRef, Derivation::Derived],
            runs: T::Hash[IssueRef, Run],
            members: T::Array[IssueRef],
            dispatched: T::Array[Dispatch],
          ).void
        end
        def initialize(reach:, derived:, runs:, members:, dispatched:)
          @reach = reach
          @derived = derived
          @runs = runs
          @members = members
          @dispatched = dispatched
        end

        # @return [Hash{IssueRef => State}] each member's state
        sig { returns(T::Hash[IssueRef, State]) }
        def states
          members.to_h { |ref| [ref, derived.fetch(ref).state] }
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
      end

      # @param graph_reader [GraphReader] where the reach is read
      # @param executor [Executor] what runs the nodes
      # @param listener [Proc] told every event
      # @param requester [String] the login the dispatches carry
      # @param runner [String] the runner label a node's dispatch carries
      # @param subtree [Boolean] stop the build at the ref's subtree
      # @param model [String, nil] `--model`, passed to every node of the reach
      # @param dry [Boolean] derive and report, start nothing
      # @param driver_run [String, nil] this driver's run URL; nil on a laptop
      # @param driver_runner [String, nil] the runner label a sub-plan's
      #   driver dispatch carries — the orchestrator pool; the node's label when nil
      sig do
        params(
          graph_reader: GraphReader,
          executor: Executor,
          listener: Listener,
          requester: String,
          runner: String,
          subtree: T::Boolean,
          model: T.nilable(String),
          dry: T::Boolean,
          driver_run: T.nilable(String),
          driver_runner: T.nilable(String),
        ).void
      end
      def initialize(graph_reader:, executor:, listener:, requester:, runner:, subtree: false, model: nil, dry: false,
        driver_run: nil, driver_runner: nil)
        @graph_reader = graph_reader
        @executor = executor
        @listener = listener
        @requester = requester
        @runner = runner
        @subtree = subtree
        @model = model
        @dry = dry
        @driver_run = driver_run
        @driver_runner = T.let(driver_runner || runner, String)
      end

      # The plans the build would enter beyond the ref's subtree, each
      # with the nodes it would run there — what the CLI shows and asks
      # about before the first pass. Empty under `subtree`.
      #
      # @param plan [IssueRef]
      # @return [Hash{IssueRef => Array<IssueRef>}] by the plan's root
      sig { params(plan: IssueRef).returns(T::Hash[IssueRef, T::Array[IssueRef]]) }
      def departures(plan)
        return {} if @subtree

        reach = @graph_reader.reach(plan)
        _runs, derived = derive(reach)
        pending = upstream_scheduled(reach).reject { |ref| derived.fetch(ref).state.satisfies_dependents? }
        pending.group_by { |ref| reach.plan_root_of(ref).ref }
      end

      # One pass: read, derive, report, start what is ready.
      #
      # @param plan [IssueRef] the ref the build stands on
      # @return [Pass]
      # @raise [BlockedLeafError] `subtree` on a leaf a blocker without a PR holds back
      # @raise [Store::UnreadableError] when the ref itself cannot be read
      sig { params(plan: IssueRef).returns(Pass) }
      def reconcile(plan)
        reach = @graph_reader.reach(plan)
        runs, derived = derive(reach)
        members = members_of(reach)
        refuse_blocked_leaf(reach, derived)
        members.each do |ref|
          emit(BuildEvent::NodeState.new(node: reach.node(ref), derived: derived.fetch(ref), run: runs[ref], external: reach.external?(ref)))
        end
        dispatched = scheduled(reach).select { |ref| startable?(ref, derived, runs) }.map { |ref| start(reach, ref) }
        Pass.new(reach: reach, derived: derived, runs: runs, members: members, dispatched: dispatched)
      end

      # The loop: reconcile, and while something is left to run — a pass
      # started something, or a run is in flight — wait for the executor
      # and reconcile again; then the tally. Without `watch` (or under
      # `dry`) one pass and the tally.
      #
      # @param plan [IssueRef]
      # @param watch [Boolean]
      # @return [BuildEvent::Tally] what the build ended on, already emitted
      sig { params(plan: IssueRef, watch: T::Boolean).returns(BuildEvent::Tally) }
      def run(plan, watch:)
        pass = reconcile(plan)
        if watch && !@dry
          while !pass.dispatched.empty? || @executor.in_flight?
            @executor.wait
            pass = reconcile(plan)
          end
        end
        tally = BuildEvent::Tally.new(plan: pass.reach.scope, states: pass.states, worktrees: pass.worktrees, logs: pass.logs)
        emit(tally)
        tally
      end

      private

      sig { params(event: BuildEvent).void }
      def emit(event)
        @listener.call(event)
      end

      # The executor's runs and the derivation over them, the nodes of
      # repos it cannot run as placeholders. A plan's own run is a driver
      # of it, so the executor is asked about the plans this driver
      # starts — a sub-plan blocker — and every node, never about the
      # plan being driven or one above it: that run is this driver's own,
      # when dispatched, and would keep it watching itself.
      #
      # @param reach [Reach]
      # @return [Array(Hash{IssueRef => Run}, Hash{IssueRef => Derivation::Derived})]
      sig { params(reach: Reach).returns([T::Hash[IssueRef, Run], T::Hash[IssueRef, Derivation::Derived]]) }
      def derive(reach)
        started_here = scheduled(reach)
        asked = reach.nodes.keys.select { |ref| !reach.plans.key?(ref) || started_here.include?(ref) }
        runs = @executor.status(asked)
        placeholders = reach.nodes.values.select { |node| node.open? && !node.sub_plan? && !@executor.runnable?(node.repo) }
        derived = Derivation.new(reach: reach, runs: runs, placeholders: placeholders.map(&:ref).to_set).call
        [runs, derived]
      end

      # @param reach [Reach]
      # @return [Array<IssueRef>] the subtree (a plan's own root excepted)
      #   then the upstream, in the reach's order
      sig { params(reach: Reach).returns(T::Array[IssueRef]) }
      def members_of(reach)
        root = T.must(reach.root)
        covered = reach.subtree.dup
        covered.merge(reach.upstream) unless @subtree
        covered.delete(root) unless leaf?(reach)
        reach.nodes.keys.select { |ref| covered.include?(ref) }
      end

      # What this driver starts: the leaf itself or the plan's direct
      # nodes, then the upstream's top-level blockers.
      #
      # @param reach [Reach]
      # @return [Array<IssueRef>]
      sig { params(reach: Reach).returns(T::Array[IssueRef]) }
      def scheduled(reach)
        root = T.must(reach.root)
        own = leaf?(reach) ? [root] : T.must(reach.plans[root]).nodes.map(&:ref)
        @subtree ? own : own + upstream_scheduled(reach)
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
      # that succeeded left its mark on GitHub — a PR, a not-planned
      # closure — and the store shows it on the next read; starting the
      # node again in the gap would run it twice.
      #
      # @param ref [IssueRef]
      # @param derived [Hash{IssueRef => Derivation::Derived}]
      # @param runs [Hash{IssueRef => Run}]
      # @return [Boolean]
      sig { params(ref: IssueRef, derived: T::Hash[IssueRef, Derivation::Derived], runs: T::Hash[IssueRef, Run]).returns(T::Boolean) }
      def startable?(ref, derived, runs)
        derived.fetch(ref).state == State::Ready && runs[ref]&.outcome != Run::Outcome::Success
      end

      # @param reach [Reach]
      # @return [Boolean] whether the ref is built as one node
      sig { params(reach: Reach).returns(T::Boolean) }
      def leaf?(reach)
        plan = reach.plans[T.must(reach.root)]
        plan.nil? || plan.leaf?
      end

      # @param reach [Reach]
      # @param derived [Hash{IssueRef => Derivation::Derived}]
      # @return [void]
      # @raise [BlockedLeafError]
      sig { params(reach: Reach, derived: T::Hash[IssueRef, Derivation::Derived]).void }
      def refuse_blocked_leaf(reach, derived)
        return unless @subtree && leaf?(reach)

        root = T.must(reach.root)
        state = derived.fetch(root)
        return unless state.state == State::Blocked

        raise BlockedLeafError,
          "#{root} is #{state.reason(from: root.owner_repo)} — a blocker with no PR to stack on; " \
            "run without --subtree to build it first"
      end

      # Start one ready node through the executor — its pass for a leaf,
      # its driver for a sub-plan — and say so.
      #
      # @param reach [Reach]
      # @param ref [IssueRef]
      # @return [Dispatch]
      sig { params(reach: Reach, ref: IssueRef).returns(Dispatch) }
      def start(reach, ref)
        dispatch = dispatch_of(reach, reach.node(ref))
        run = @dry ? nil : @executor.dispatch(dispatch)
        emit(BuildEvent::Dispatched.new(dispatch: dispatch, run: run, dry: @dry))
        dispatch
      end

      # @param reach [Reach]
      # @param node [Node]
      # @return [Dispatch] a driver for a sub-plan; the node's pass, on its
      #   blockers' open PRs, otherwise
      sig { params(reach: Reach, node: Node).returns(Dispatch) }
      def dispatch_of(reach, node)
        if node.sub_plan?
          Dispatch.new(plan: node.ref, node: nil, requester: @requester, id: Dispatch.mint_id, model: @model,
            driver_run: @driver_run, runner: @driver_runner, title: node.title)
        else
          Dispatch.new(
            plan: node.parent || node.ref, node: node.ref, bases: bases_of(reach, node), requester: @requester,
            id: Dispatch.mint_id, model: @model, driver_run: @driver_run, runner: @runner, title: node.title,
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
