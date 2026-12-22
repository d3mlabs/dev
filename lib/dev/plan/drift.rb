# typed: strict
# frozen_string_literal: true

require_relative "body"
require_relative "node"
require_relative "plan"

module Dev
  module Plan
    # What a plan edit reaches among the plan's nodes (plans#104, *an edit
    # to another plan is an authoring act*; dev#1079): a node's Background
    # links the parent's section anchors, and `build-node` hands every
    # node the parent's TL;DR and Key decisions, so an edit to one of
    # those sections leaves the node's spec — or the brief a running pass
    # already read — behind the body. The drift is the anchors whose
    # section differs between the body the nodes were written against
    # and the body being pushed, and the open nodes linking one of them.
    #
    # Pure over two bodies: states are the derivation's, the refusal the
    # verb's.
    class Drift
      extend T::Sig

      # The anchors every node links whether or not its body spells them:
      # the sections the brief splices for every node of the plan.
      SHARED_ANCHORS = T.let(
        [Body.anchor(Body::TLDR_HEADING), Body.anchor(Body::KEY_DECISIONS_HEADING)].freeze,
        T::Array[String],
      )

      # One node the edit reaches, with the anchors it links that changed.
      class Affected
        extend T::Sig

        sig { returns(Node) }
        attr_reader :node

        # @return [Array<String>] the changed anchors the node links, in the body's order
        sig { returns(T::Array[String]) }
        attr_reader :anchors

        sig { params(node: Node, anchors: T::Array[String]).void }
        def initialize(node:, anchors:)
          @node = node
          @anchors = anchors
        end
      end

      # @param before [Body] the body the nodes were written against — the last synced one
      # @param after [Body] the body being pushed
      sig { params(before: Body, after: Body).void }
      def initialize(before:, after:)
        @before = before
        @after = after
      end

      # The anchors whose section changed: edited, removed, or added — a
      # node cannot link a section that is not there yet, so an addition
      # reaches nothing, but it is drift all the same.
      #
      # @return [Array<String>] in the before body's order, the additions last
      sig { returns(T::Array[String]) }
      def changed_anchors
        previous = @before.anchored_sections
        current = @after.anchored_sections
        (previous.keys | current.keys).reject { |anchor| previous[anchor] == current[anchor] }
      end

      # The plan's open nodes the edit reaches: each with the changed
      # anchors it links, the shared ones counted for every node. A
      # closed node's spec is history; nothing reads it again.
      #
      # @param plan [Plan] the plan the bodies are the root of
      # @return [Array<Affected>] in the plan's order
      sig { params(plan: Plan).returns(T::Array[Affected]) }
      def affected(plan)
        changed = changed_anchors
        return [] if changed.empty?

        plan.nodes.select(&:open?).filter_map do |node|
          linked = SHARED_ANCHORS | node.body.anchors_linking(plan.ref)
          anchors = changed.select { |anchor| linked.include?(anchor) }
          Affected.new(node: node, anchors: anchors) unless anchors.empty?
        end
      end
    end
  end
end
