# typed: strict
# frozen_string_literal: true

require "set"
require_relative "issue_ref"
require_relative "node"
require_relative "plan"
require_relative "reach"
require_relative "store"

module Dev
  module Plan
    # Reads a ref's reach off the store: the single graph reader every
    # verb and surface shares (plans#104). Stateless over its port — one
    # walk per call, the store in the constructor, the ref as the argument,
    # a Reach out.
    #
    # The walk: the ref's plan, whole; every sub-plan beneath it, whole
    # (derivation needs each node's state, and `--deep` shows them); then
    # the upstream closure — every blocker outside the subtree, its own
    # plan loaded so its root's hold is known, its blockers followed in
    # turn. `subtree:` narrows what is shown, never what is loaded; `deep:`
    # shows a sub-plan's nodes under it instead of the sub-plan alone.
    #
    # What a read costs is the store's, and the walk spends as few as it
    # can (plans#136): a node its parent's listing counted no sub-issues
    # for is never fetched — the listing carries its every fact — and a
    # blocker nothing has listed is read as a leaf first, whole only when
    # that read counts sub-issues; a root is read whole, since nothing is
    # known of it before its fetch.
    class GraphReader
      extend T::Sig

      # @param store [Store] where plans are read
      sig { params(store: Store).void }
      def initialize(store:)
        @store = store
      end

      # The reach of one ref — a plan, a sub-plan or a leaf.
      #
      # @param ref [IssueRef]
      # @param subtree [Boolean] show the subtree alone, externals waiting in
      #   place (a bare `graph`); false shows the whole reach (`--reach`)
      # @param deep [Boolean] show every sub-plan's nodes under it
      # @return [Reach]
      # @raise [Store::UnreadableError] when the ref itself cannot be read
      sig { params(ref: IssueRef, subtree: T::Boolean, deep: T::Boolean).returns(Reach) }
      def reach(ref, subtree: false, deep: false)
        Walk.new(store: @store, scope: ref.to_s, root: ref, roots: [ref], subtree_only: subtree, deep: deep).run
      end

      # The org's graph: every open plan of the plans repo as a node, the
      # cross-plan edges between them — the per-plan reader run on a bigger
      # root.
      #
      # @param owner_repo [String] the org plans repo
      # @param deep [Boolean] show every plan's nodes under it
      # @return [Reach]
      sig { params(owner_repo: String, deep: T::Boolean).returns(Reach) }
      def org(owner_repo, deep: false)
        roots = @store.open_plans(owner_repo)
        Walk.new(store: @store, scope: owner_repo, root: nil, roots: roots, subtree_only: false, deep: deep).run
      end

      # A node's parent chain, the node first and its plan's root last,
      # each read as a leaf — the cheapest read that names the parent
      # (plans#136). What an event at the node reaches is read off it.
      #
      # @param ref [IssueRef]
      # @return [Array<Node>]
      # @raise [Store::UnreadableError] when the node or an ancestor cannot be read
      sig { params(ref: IssueRef).returns(T::Array[Node]) }
      def lineage(ref)
        chain = T.let([], T::Array[Node])
        next_ref = T.let(ref, T.nilable(IssueRef))
        # A parent chain is a tree's path and GitHub keeps it acyclic; a
        # store of hand-written files may not, and a loop reads once.
        while next_ref && chain.none? { |node| node.ref == next_ref }
          node = @store.fetch_leaf(next_ref)
          chain << node
          next_ref = node.parent
        end
        chain
      end

      # The roots of every plan a change at the node reaches (plans#121):
      # its own plan's, and the plan of each issue that is blocked by the
      # node or by an ancestor of it — a sub-plan another plan's node
      # waits on moves when a node under it does. Each root once, the
      # node's own first.
      #
      # @param ref [IssueRef]
      # @return [Array<IssueRef>]
      # @raise [Store::UnreadableError] when the node or an ancestor cannot be read
      sig { params(ref: IssueRef).returns(T::Array[IssueRef]) }
      def reached_roots(ref)
        own = lineage(ref)
        dependents = own.flat_map { |node| @store.blocking(node.ref) }.uniq
        [T.must(own.last).ref, *dependents.map { |dependent| T.must(lineage(dependent).last).ref }].uniq
      end

      # Every open plan of a repo as its root node — what a `Reconcile`
      # picks the driver's active plans from, each read as a leaf for its
      # assignees and labels.
      #
      # @param owner_repo [String] "owner/repo"
      # @return [Array<Node>]
      # @raise [Store::UnreadableError] when an open plan cannot be read
      sig { params(owner_repo: String).returns(T::Array[Node]) }
      def open_roots(owner_repo)
        @store.open_plans(owner_repo).map { |ref| @store.fetch_leaf(ref) }
      end

      # One walk's accumulating state; built, run once, discarded.
      class Walk
        extend T::Sig

        sig do
          params(
            store: Store,
            scope: String,
            root: T.nilable(IssueRef),
            roots: T::Array[IssueRef],
            subtree_only: T::Boolean,
            deep: T::Boolean,
          ).void
        end
        def initialize(store:, scope:, root:, roots:, subtree_only:, deep:)
          @store = store
          @scope = scope
          @root = root
          @roots = roots
          @subtree_only = subtree_only
          @deep = deep
          @nodes = T.let({}, T::Hash[IssueRef, Node])
          @plans = T.let({}, T::Hash[IssueRef, Plan])
          @shown = T.let([], T::Array[IssueRef])
          @subtree = T.let(Set.new, T::Set[IssueRef])
          @upstream = T.let(Set.new, T::Set[IssueRef])
          @checked = T.let([], T::Array[IssueRef])
          @unreadable = T.let({}, T::Hash[IssueRef, String])
        end

        # @return [Reach]
        # @raise [Store::UnreadableError] when a root cannot be read
        sig { returns(Reach) }
        def run
          @roots.each do |ref|
            plan = load(ref)
            @checked << ref
            # The root's own hold may be its plan's: a leaf or a sub-plan
            # given as the ref reads `held` from the root above it.
            parent = plan.root.parent
            load_or_record(parent) if parent && !@plans.key?(parent)
            enter_subtree(plan)
            show_root(plan)
          end
          follow_upstream
          Reach.new(
            root: @root, scope: @scope, nodes: @nodes, plans: @plans, shown: @shown, subtree: @subtree,
            upstream: @upstream, checked: @checked, unreadable: @unreadable,
          )
        end

        private

        # List what a root stands for. One ref's graph is its plan's nodes
        # (a leaf is its own one node); the org's graph is every open plan
        # as a node, `deep` opening each beneath it.
        #
        # @param plan [Plan] a root's plan
        # @return [void]
        sig { params(plan: Plan).void }
        def show_root(plan)
          if @root.nil?
            show(plan.ref)
            show_nodes(plan) if @deep
          elsif plan.leaf?
            show(plan.ref)
          else
            show_nodes(plan)
          end
        end

        # Fetch a plan once and remember every node it carries.
        #
        # @param ref [IssueRef]
        # @return [Plan]
        # @raise [Store::UnreadableError]
        sig { params(ref: IssueRef).returns(Plan) }
        def load(ref)
          @plans[ref] ||= begin
            plan = @store.fetch(ref)
            # The first reading of a node stands: a plan's listing and the
            # node's own fetch carry the same facts.
            [plan.root, *plan.nodes].each { |node| @nodes[node.ref] ||= node }
            plan
          end
        end

        # Mark a plan's root and every descendant as inside the subtree,
        # loading each sub-plan whole on the way down; under `deep` each
        # sub-plan is checked too.
        #
        # @param plan [Plan]
        # @return [void]
        sig { params(plan: Plan).void }
        def enter_subtree(plan)
          load_descendants(plan)
          @subtree << plan.ref
          descendants(plan.ref).each { |ref| @subtree << ref }
          @checked.concat(sub_plans_under(plan.ref)) if @deep
        end

        # Load every sub-plan beneath a plan, whole, recursively.
        #
        # @param plan [Plan]
        # @return [void]
        sig { params(plan: Plan).void }
        def load_descendants(plan)
          plan.nodes.each do |node|
            next unless node.plan? && !@plans.key?(node.ref)

            sub_plan = load_or_record(node.ref)
            load_descendants(sub_plan) if sub_plan
          end
        end

        # @param ref [IssueRef] a loaded plan's root
        # @return [Array<IssueRef>] every node beneath it, depth first
        sig { params(ref: IssueRef).returns(T::Array[IssueRef]) }
        def descendants(ref)
          plan = @plans[ref]
          return [] if plan.nil?

          plan.nodes.flat_map { |node| [node.ref, *descendants(node.ref)] }
        end

        # @param ref [IssueRef] a node
        # @return [Array<IssueRef>] the sub-plans beneath it, itself excluded
        sig { params(ref: IssueRef).returns(T::Array[IssueRef]) }
        def sub_plans_under(ref)
          plan = @plans[ref]
          return [] if plan.nil?

          plan.nodes.select { |node| @plans.key?(node.ref) }.flat_map { |node| [node.ref, *sub_plans_under(node.ref)] }
        end

        # List a plan's nodes; under `deep`, each sub-plan's nodes right
        # after it.
        #
        # @param plan [Plan]
        # @return [void]
        sig { params(plan: Plan).void }
        def show_nodes(plan)
          plan.nodes.each do |node|
            show(node.ref)
            sub_plan = @plans[node.ref]
            show_nodes(sub_plan) if @deep && sub_plan
          end
        end

        # @param ref [IssueRef]
        # @return [void]
        sig { params(ref: IssueRef).void }
        def show(ref)
          @shown << ref unless @shown.include?(ref)
        end

        # The upstream closure: every blocker of a loaded subtree node that
        # lies outside the subtree, then its blockers, until nothing new.
        # Each external's own plan is loaded so its root's hold is read and
        # its siblings' edges are known; shown unless the view is the
        # subtree alone.
        #
        # @return [void]
        sig { void }
        def follow_upstream
          covered = T.let(@subtree.dup, T::Set[IssueRef])
          queue = blockers_outside(@subtree.to_a, covered)
          until queue.empty?
            ref = T.must(queue.shift)
            next unless covered.add?(ref)

            node = external_node(ref)
            next if node.nil?

            # A sub-plan blocker is built through its nodes: they are the
            # reach's too, whatever the view shows of them.
            members = [ref, *descendants(ref)]
            covered.merge(members)
            @upstream.merge(members)
            show_external(node)
            queue.concat(blockers_outside(members, covered))
          end
        end

        # @param refs [Array<IssueRef>] loaded nodes
        # @param covered [Set<IssueRef>] what the reach already accounts for
        # @return [Array<IssueRef>] their blockers not yet accounted for
        sig { params(refs: T::Array[IssueRef], covered: T::Set[IssueRef]).returns(T::Array[IssueRef]) }
        def blockers_outside(refs, covered)
          refs.flat_map { |ref| @nodes[ref]&.blocked_by || [] }.uniq.reject { |blocker| covered.include?(blocker) }
        end

        # An external blocker's node, its parent's plan loaded for its
        # root's hold, and — for a sub-plan — its own plan and every
        # sub-plan beneath it.
        #
        # @param ref [IssueRef]
        # @return [Node, nil] nil when the store cannot read it
        sig { params(ref: IssueRef).returns(T.nilable(Node)) }
        def external_node(ref)
          # A node a loaded plan already lists is known whole; one nothing
          # has listed is read as a leaf, the cheapest read that says what
          # it is. Only a sub-plan needs its own fetch, for its nodes.
          known = @nodes[ref] || read_leaf(ref)
          return nil if known.nil?

          if known.plan? && !@plans.key?(ref)
            own = load_or_record(ref)
            return nil if own.nil?

            load_descendants(own)
          end
          parent = known.parent
          load_or_record(parent) if parent && !@plans.key?(parent)
          known
        end

        # A blocker nothing has listed, read without a sub-issue page: its
        # node remembered, and — counting no sub-issues — its plan, which
        # is itself.
        #
        # @param ref [IssueRef]
        # @return [Node, nil] nil when unreadable, the reason recorded
        sig { params(ref: IssueRef).returns(T.nilable(Node)) }
        def read_leaf(ref)
          node = @store.fetch_leaf(ref)
          @nodes[ref] = node
          @plans[ref] = Plan.new(root: node, nodes: []) unless node.plan?
          node
        rescue Store::UnreadableError => e
          @unreadable[ref] = e.message
          nil
        end

        # @param node [Node] an external blocker
        # @return [void]
        sig { params(node: Node).void }
        def show_external(node)
          return if @subtree_only

          show(node.ref)
          sub_plan = @plans[node.ref]
          show_nodes(sub_plan) if @deep && sub_plan && !sub_plan.leaf?
        end

        # @param ref [IssueRef]
        # @return [Plan, nil] nil when unreadable, the reason recorded
        sig { params(ref: IssueRef).returns(T.nilable(Plan)) }
        def load_or_record(ref)
          load(ref)
        rescue Store::UnreadableError => e
          @unreadable[ref] = e.message
          nil
        end
      end
      private_constant :Walk
    end
  end
end
