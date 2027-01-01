# typed: strict
# frozen_string_literal: true

require "set"
require_relative "driver_identity"
require_relative "edge"
require_relative "issue_ref"
require_relative "node"
require_relative "plan"
require_relative "requester"

module Dev
  module Plan
    # Everything a build of a ref could drive (plans#104, *a build is the
    # ref's subtree; `--reach` is the selection that follows blockers into
    # other plans*): the ref's subtree plus, transitively, every node its
    # nodes are blocked by, in whatever plan — each node outside the
    # subtree labelled with its plan. In the subtree view (a bare `graph`)
    # the same graph is loaded but only the subtree is shown, its external
    # blockers waiting in place; `--reach` shows it all; under `--org` the
    # roots are every open plan of the org plans repo. Derivation is whole
    # on every view: every plan the reach touches is loaded entire, so a
    # node's state never depends on what the view left out.
    #
    # Built by GraphReader; read by the derivation, the checks and the
    # snapshot. `nodes` is everything loaded; `shown` what the view lists,
    # in discovery order (the topology sorts it).
    class Reach
      extend T::Sig

      # @return [IssueRef, nil] the ref the graph stands on; nil for `--org`
      sig { returns(T.nilable(IssueRef)) }
      attr_reader :root

      # @return [String] what the snapshot's `plan` names: the ref, or the
      #   org plans repo
      sig { returns(String) }
      attr_reader :scope

      # @return [Hash{IssueRef => Node}] every node loaded
      sig { returns(T::Hash[IssueRef, Node]) }
      attr_reader :nodes

      # @return [Hash{IssueRef => Plan}] every plan loaded, by its root
      sig { returns(T::Hash[IssueRef, Plan]) }
      attr_reader :plans

      # @return [Array<IssueRef>] the nodes the view lists
      sig { returns(T::Array[IssueRef]) }
      attr_reader :shown

      # @return [Set<IssueRef>] the refs inside the ref's subtree (the
      #   root and every descendant); under `--org`, every open plan's
      sig { returns(T::Set[IssueRef]) }
      attr_reader :subtree

      # @return [Set<IssueRef>] the refs the reach followed out of the
      #   subtree: every blocker of a subtree node outside it, transitively,
      #   a sub-plan blocker with its nodes — what a build drives beyond
      #   the subtree, whatever the view shows
      sig { returns(T::Set[IssueRef]) }
      attr_reader :upstream

      # @return [Array<IssueRef>] the plans the check applies to, by root
      sig { returns(T::Array[IssueRef]) }
      attr_reader :checked

      # @return [Hash{IssueRef => String}] refs the store could not read,
      #   with its reason
      sig { returns(T::Hash[IssueRef, String]) }
      attr_reader :unreadable

      sig do
        params(
          root: T.nilable(IssueRef),
          scope: String,
          nodes: T::Hash[IssueRef, Node],
          plans: T::Hash[IssueRef, Plan],
          shown: T::Array[IssueRef],
          subtree: T::Set[IssueRef],
          upstream: T::Set[IssueRef],
          checked: T::Array[IssueRef],
          unreadable: T::Hash[IssueRef, String],
        ).void
      end
      def initialize(root:, scope:, nodes:, plans:, shown:, subtree:, upstream:, checked:, unreadable:)
        @root = root
        @scope = scope
        @nodes = T.let(nodes.freeze, T::Hash[IssueRef, Node])
        @plans = T.let(plans.freeze, T::Hash[IssueRef, Plan])
        @shown = T.let(shown.freeze, T::Array[IssueRef])
        @subtree = T.let(subtree.freeze, T::Set[IssueRef])
        @upstream = T.let(upstream.freeze, T::Set[IssueRef])
        @checked = T.let(checked.freeze, T::Array[IssueRef])
        @unreadable = T.let(unreadable.freeze, T::Hash[IssueRef, String])
      end

      # @param ref [IssueRef]
      # @return [Node]
      # @raise [KeyError] for a ref the reach never loaded
      sig { params(ref: IssueRef).returns(Node) }
      def node(ref)
        @nodes.fetch(ref)
      end

      # @param ref [IssueRef]
      # @return [Boolean] whether the reach loaded the ref
      sig { params(ref: IssueRef).returns(T::Boolean) }
      def include?(ref)
        @nodes.key?(ref)
      end

      # @param ref [IssueRef]
      # @return [Boolean] whether the ref lies outside the subtree — a node
      #   the view labels with its plan
      sig { params(ref: IssueRef).returns(T::Boolean) }
      def external?(ref)
        !@subtree.include?(ref)
      end

      # Whether the root is built as one node: a leaf, or a plan whose own
      # read the store refused. False for `--org`, which stands on no ref.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def leaf?
        root = @root
        return false if root.nil?

        plan = @plans[root]
        plan.nil? || plan.leaf?
      end

      # The nodes a build of the root drives, in load order — what its
      # driver says a `state` for on every pass and what a board over it
      # lists: the subtree, the root itself only when it is a leaf, and
      # under `upstream` every node the reach followed out of it.
      #
      # @param upstream [Boolean] whether the build is a `--reach` one
      # @return [Array<IssueRef>]
      sig { params(upstream: T::Boolean).returns(T::Array[IssueRef]) }
      def members(upstream:)
        covered = @subtree.dup
        covered.merge(@upstream) if upstream
        root = @root
        covered.delete(root) if root && !leaf?
        @nodes.keys.select { |ref| covered.include?(ref) }
      end

      # The leaves among some loaded refs, in the order given: the nodes
      # that have a pass and so a run — a plan has neither (plans#139,
      # *one driver per tree*), so whatever asks an executor or the
      # machine's records about refs asks about these.
      #
      # @param refs [Array<IssueRef>] loaded refs; every loaded one by default
      # @return [Array<IssueRef>]
      sig { params(refs: T::Array[IssueRef]).returns(T::Array[IssueRef]) }
      def leaves(refs = @nodes.keys)
        refs.reject { |ref| node(ref).plan? }
      end

      # The root of the plan a node belongs to: its parent when it has one,
      # itself otherwise. Where the hold a dependent reads as *held by its
      # plan* lives.
      #
      # @param ref [IssueRef]
      # @return [Node]
      sig { params(ref: IssueRef).returns(Node) }
      def plan_root_of(ref)
        parent = node(ref).parent
        parent && include?(parent) ? node(parent) : node(ref)
      end

      # The node's driver (plans#139, *the driver is the assignee*): the
      # driving identity among its own assignees, else its nearest
      # ancestor's — walking up as `plan_root_of` walks, one parent at a
      # time while the reach loaded it — and none when no node on the way
      # up has one: a root with no driver is not driven, and nothing
      # under it is. Read from the store's facts alone, so every relay
      # derives the same driver for a node.
      #
      # @param ref [IssueRef] a loaded node
      # @return [DriverIdentity, nil] nil when nothing drives the node
      # @raise [KeyError] for a ref the reach never loaded
      sig { params(ref: IssueRef).returns(T.nilable(DriverIdentity)) }
      def driver_of(ref)
        lineage(ref).each do |node|
          own = DriverIdentity.among(node.assignees)
          return own if own
        end
        nil
      end

      # The node's requester (plans#139, *three roles on a dispatch*;
      # dev#1298) — who the PR's `Requested by` line names and whose
      # review it asks — by one rule: the node's human assignees, its
      # assignees less its driver and any machine login; else its plan's
      # the same way, up the ancestors the reach loaded as `driver_of`
      # walks them; else the sender of the event that ticked the pass,
      # when it has one; else the driver. Nobody when the lineage names
      # no human, no sender was given and nothing drives the node.
      #
      # @param ref [IssueRef] a loaded node
      # @param sender [String, nil] the login that sent the event ticking
      #   this pass (plans#121's ticks); nil for the long driver, and for
      #   `graph`, which has no pass
      # @return [Requester, nil] nil when nothing names one
      # @raise [KeyError] for a ref the reach never loaded
      sig { params(ref: IssueRef, sender: T.nilable(String)).returns(T.nilable(Requester)) }
      def requester_of(ref, sender: nil)
        driver = driver_of(ref)
        lineage(ref).each do |node|
          humans = Requester.humans(node.assignees, driver: driver)
          return Requester.new(logins: humans) unless humans.empty?
        end
        return Requester.new(logins: [sender]) if sender

        driver && Requester.new(logins: [driver.login])
      end

      # The same reach with one node replaced by another reading of it
      # (dev#1281): the node among `nodes` and in every plan that carries
      # it, the selection untouched — what a board applies a store's
      # readback to, so the derivation over it answers as the next pass's
      # read would.
      #
      # @param node [Node] the node as it now reads
      # @return [Reach]
      # @raise [KeyError] for a ref the reach never loaded
      sig { params(node: Node).returns(Reach) }
      def with_node(node)
        node(node.ref)
        self.class.new(
          root: @root, scope: @scope, nodes: @nodes.merge(node.ref => node), plans: @plans.transform_values { |plan| plan.with_node(node) },
          shown: @shown, subtree: @subtree, upstream: @upstream, checked: @checked, unreadable: @unreadable,
        )
      end

      # @return [Array<Edge>] every edge among the shown nodes
      sig { returns(T::Array[Edge]) }
      def edges
        shown_set = @shown.to_set
        @shown.flat_map { |ref| node(ref).edges.select { |edge| shown_set.include?(edge.to) } }
      end

      # The node, then each ancestor the reach loaded, nearest first —
      # the walk `plan_root_of` makes one step of: one parent at a time,
      # stopping at the first the reach never loaded.
      #
      # @param ref [IssueRef] a loaded node
      # @return [Array<Node>]
      # @raise [KeyError] for a ref the reach never loaded
      sig { params(ref: IssueRef).returns(T::Array[Node]) }
      def lineage(ref)
        nodes = [node(ref)]
        while (parent = nodes.last.parent) && include?(parent)
          nodes << node(parent)
        end
        nodes
      end

      # The loaded nodes whose `blocked_by` names the ref — the other end
      # of each edge into it, in load order: what a change at the ref
      # reaches first (plans#121).
      #
      # @param ref [IssueRef]
      # @return [Array<IssueRef>]
      sig { params(ref: IssueRef).returns(T::Array[IssueRef]) }
      def dependents(ref)
        @nodes.values.select { |node| node.blocked_by.include?(ref) }.map(&:ref)
      end

      # Every node beneath a loaded plan's root, depth first — the nodes
      # a plan's hold, assignee or closure is read down to.
      #
      # @param ref [IssueRef] a loaded node; a leaf has none
      # @return [Array<IssueRef>]
      sig { params(ref: IssueRef).returns(T::Array[IssueRef]) }
      def descendants(ref)
        plan = @plans[ref]
        return [] if plan.nil?

        plan.nodes.flat_map { |node| [node.ref, *descendants(node.ref)] }
      end
    end
  end
end
