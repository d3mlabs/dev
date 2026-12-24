# typed: strict
# frozen_string_literal: true

require "set"
require_relative "edge"
require_relative "issue_ref"
require_relative "node"

module Dev
  module Plan
    # The shape of a set of nodes under their `blocked_by` edges: each
    # node's depth (the longest chain of blockers under it — Kahn's layer),
    # the order a view lists them in (depth, then title), the critical path
    # and any cycle. Depth is a derived attribute kept for deterministic
    # ordering and grouping, never for scheduling (plans#104, *the driver
    # is readiness-driven; waves are not a concept*).
    #
    # Edges to nodes outside the set are ignored: in the subtree view an
    # external blocker adds no depth, since nothing here dispatches it.
    class Topology
      extend T::Sig

      # @param nodes [Array<Node>] the nodes in view
      # @param edges [Array<Edge>] the edges among them
      sig { params(nodes: T::Array[Node], edges: T::Array[Edge]).void }
      def initialize(nodes:, edges:)
        @nodes = T.let(nodes.to_h { |node| [node.ref, node] }, T::Hash[IssueRef, Node])
        in_view = edges.select { |edge| @nodes.key?(edge.from) && @nodes.key?(edge.to) }
        @blockers = T.let(
          @nodes.keys.to_h { |ref| [ref, in_view.select { |edge| edge.from == ref }.map(&:to)] },
          T::Hash[IssueRef, T::Array[IssueRef]],
        )
        @depths = T.let({}, T::Hash[IssueRef, Integer])
        @cycles = T.let(nil, T.nilable(T::Array[T::Array[IssueRef]]))
        @cyclic = T.let(nil, T.nilable(T::Set[IssueRef]))
      end

      # @param ref [IssueRef] a node in view
      # @return [Integer] 0 for a node with no blocker in view, or on a cycle
      sig { params(ref: IssueRef).returns(Integer) }
      def depth(ref)
        depth_of(ref, Set.new)
      end

      # @return [Array<IssueRef>] every node, by depth then title
      sig { returns(T::Array[IssueRef]) }
      def order
        @nodes.keys.sort_by { |ref| [depth(ref), T.must(@nodes[ref]).title, ref.to_s] }
      end

      # The longest chain, from its first node to its last; empty for no
      # nodes.
      #
      # @return [Array<IssueRef>]
      sig { returns(T::Array[IssueRef]) }
      def critical_path
        return [] if @nodes.empty?

        # max_by keeps the first of equals, and order lists the deepest
        # nodes by title: the path is the same on every read.
        last = T.must(order.max_by { |ref| depth(ref) })
        path = [last]
        loop do
          deepest = @blockers.fetch(last).reject { |blocker| path.include?(blocker) }.max_by { |blocker| depth(blocker) }
          break if deepest.nil? || depth(deepest) >= depth(last)

          path << deepest
          last = deepest
        end
        path.reverse
      end

      # Every cycle among the edges in view, each as the refs along it.
      #
      # @return [Array<Array<IssueRef>>]
      sig { returns(T::Array[T::Array[IssueRef]]) }
      def cycles
        @cycles ||= begin
          found = T.let([], T::Array[T::Array[IssueRef]])
          finished = T.let(Set.new, T::Set[IssueRef])
          @nodes.each_key { |ref| walk_cycles(ref, [], finished, found) }
          found
        end
      end

      private

      # A node on a cycle has no well-defined chain under it: it is depth
      # 0, whichever member the walk enters first, so the order is the
      # same on every read while the check names the cycle.
      sig { params(ref: IssueRef, visiting: T::Set[IssueRef]).returns(Integer) }
      def depth_of(ref, visiting)
        cached = @depths[ref]
        return cached if cached
        return 0 if cyclic.include?(ref) || !visiting.add?(ref)

        blockers = @blockers.fetch(ref)
        depth = blockers.empty? ? 0 : 1 + T.must(blockers.map { |blocker| depth_of(blocker, visiting) }.max)
        visiting.delete(ref)
        @depths[ref] = depth
      end

      # @return [Set<IssueRef>] every node on some cycle
      sig { returns(T::Set[IssueRef]) }
      def cyclic
        @cyclic ||= cycles.flatten.to_set
      end

      # Depth-first over the blocker edges; a blocker on the current path
      # closes a cycle, recorded once from its first node.
      sig do
        params(
          ref: IssueRef, path: T::Array[IssueRef], finished: T::Set[IssueRef], found: T::Array[T::Array[IssueRef]],
        ).void
      end
      def walk_cycles(ref, path, finished, found)
        return if finished.include?(ref)

        if (start = path.index(ref))
          cycle = T.must(path[start..])
          found << cycle unless found.any? { |known| known.to_set == cycle.to_set }
          return
        end

        @blockers.fetch(ref).each { |blocker| walk_cycles(blocker, [*path, ref], finished, found) }
        finished << ref
      end
    end
  end
end
