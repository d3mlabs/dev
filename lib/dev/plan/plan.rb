# typed: strict
# frozen_string_literal: true

require_relative "edge"
require_relative "issue_ref"
require_relative "node"

module Dev
  module Plan
    # The aggregate the store loads whole by identity: an issue and its
    # native sub-issues, the unit `dev plan build <ref>` drives. A leaf is
    # a plan of no nodes — a subtree of one (plans#104, *the unit of
    # execution is the plan*). A child that has sub-issues of its own is a
    # sub-plan: one node here, a plan of its own when fetched by its ref.
    class Plan
      extend T::Sig

      # A ref asked of a plan that holds no node by it: a wiring error in
      # the caller, which should walk `nodes` or test `include?` first.
      class UnknownNodeError < KeyError; end

      sig { returns(Node) }
      attr_reader :root

      # @return [Array<Node>] the root's direct sub-issues, GitHub's order
      sig { returns(T::Array[Node]) }
      attr_reader :nodes

      # @param root [Node] the issue fetched
      # @param nodes [Array<Node>] its sub-issues
      sig { params(root: Node, nodes: T::Array[Node]).void }
      def initialize(root:, nodes:)
        @root = root
        @nodes = nodes
        @by_ref = T.let(nodes.to_h { |node| [node.ref, node] }, T::Hash[IssueRef, Node])
      end

      sig { returns(IssueRef) }
      def ref
        root.ref
      end

      # @return [Boolean] whether the plan is built as one node
      sig { returns(T::Boolean) }
      def leaf?
        nodes.empty?
      end

      # @param ref [IssueRef]
      # @return [Boolean] whether the ref is one of this plan's nodes
      sig { params(ref: IssueRef).returns(T::Boolean) }
      def include?(ref)
        @by_ref.key?(ref)
      end

      # @param ref [IssueRef]
      # @return [Node]
      # @raise [UnknownNodeError]
      sig { params(ref: IssueRef).returns(Node) }
      def node(ref)
        @by_ref.fetch(ref) { raise UnknownNodeError, "#{self.ref} has no node #{ref}" }
      end

      # The same plan with one node replaced by another reading of it —
      # the root or a sub-issue, whichever carries the ref; the plan as
      # it is when neither does.
      #
      # @param node [Node] the node as it now reads
      # @return [Plan]
      sig { params(node: Node).returns(Plan) }
      def with_node(node)
        return self unless root.ref == node.ref || include?(node.ref)

        self.class.new(
          root: root.ref == node.ref ? node : root,
          nodes: nodes.map { |candidate| candidate.ref == node.ref ? node : candidate },
        )
      end

      # @return [Array<Edge>] every `blocked_by` edge of the root and its nodes
      sig { returns(T::Array[Edge]) }
      def edges
        [root, *nodes].flat_map(&:edges)
      end

      # @return [Array<IssueRef>] blockers of the nodes that are not nodes here
      sig { returns(T::Array[IssueRef]) }
      def external_blockers
        nodes.flat_map(&:blocked_by).uniq.reject { |blocker| include?(blocker) }
      end

      # The nodes no sibling waits on: where the plan's work ends. A sink
      # whose Provides realizes no root entry is a dead end the check names.
      #
      # @return [Array<Node>]
      sig { returns(T::Array[Node]) }
      def sinks
        waited_on = nodes.flat_map(&:blocked_by)
        nodes.reject { |node| waited_on.include?(node.ref) }
      end
    end
  end
end
