# typed: strict
# frozen_string_literal: true

require_relative "body"
require_relative "check"
require_relative "issue_ref"
require_relative "node"
require_relative "node_draft"
require_relative "plan"
require_relative "store"

module Dev
  module Plan
    # The plan as a staged split would leave it, read through the Store
    # port so `graph --check` judges the proposal before anything is
    # created: the real plan's root over its nodes as they would be — a
    # node the stage rewrites carries the draft's body, a node the stage
    # creates is a provisional ref with the draft's body, labels and
    # edges, every other node and every other issue is the real store's.
    class ProposedPlanStore < Store
      extend T::Sig

      # Where provisional numbers start: past any issue a repo has, so a
      # message naming one reads as nothing real until `describe` names
      # the draft.
      PROVISIONAL_BASE = 9_000_000

      # @param store [Store] the real one
      # @param plan [Plan] the plan being split, as the real store reads it
      # @param drafts [Array<NodeDraft>] the stage
      # @param champion [String, nil] the login a manual node is assigned at apply
      sig { params(store: Store, plan: Plan, drafts: T::Array[NodeDraft], champion: T.nilable(String)).void }
      def initialize(store:, plan:, drafts:, champion:)
        super()
        @store = store
        @plan = plan
        @drafts = drafts
        @champion = champion
        @refs = T.let(
          drafts.each_with_index.to_h do |draft, index|
            [draft.basename, draft.node || IssueRef.new(owner_repo: draft.repo, number: PROVISIONAL_BASE + index)]
          end,
          T::Hash[String, IssueRef],
        )
      end

      # @return [Hash{String => IssueRef}] each draft's ref — provisional for a node to create
      sig { returns(T::Hash[String, IssueRef]) }
      attr_reader :refs

      sig { override.params(ref: IssueRef).returns(Plan) }
      def fetch(ref)
        return proposed_plan if ref == @plan.ref

        draft = @drafts.find { |candidate| @refs.fetch(candidate.basename) == ref }
        return @store.fetch(ref) if draft.nil?
        return Plan.new(root: proposed_node(draft), nodes: []) if draft.node.nil?

        Plan.new(root: proposed_node(draft), nodes: @store.fetch(ref).nodes)
      end

      sig { override.params(ref: IssueRef).returns(Node) }
      def fetch_leaf(ref)
        return proposed_plan.root if ref == @plan.ref

        draft = @drafts.find { |candidate| @refs.fetch(candidate.basename) == ref }
        draft.nil? ? @store.fetch_leaf(ref) : proposed_node(draft)
      end

      sig { override.params(owner_repo: String).returns(T::Array[IssueRef]) }
      def open_plans(owner_repo)
        @store.open_plans(owner_repo)
      end

      # @param check [Check] a finding over this store
      # @return [String] the finding with every provisional ref named as its draft
      sig { params(check: Check).returns(String) }
      def describe(check)
        @refs.reduce(check.to_s) do |text, (basename, ref)|
          ref.number >= PROVISIONAL_BASE ? text.gsub(ref.to_s, basename) : text
        end
      end

      private

      # @return [Plan] the root over the nodes as the stage leaves them
      sig { returns(Plan) }
      def proposed_plan
        rewritten = @drafts.filter_map(&:node)
        nodes = @plan.nodes.reject { |node| rewritten.include?(node.ref) } + @drafts.map { |draft| proposed_node(draft) }
        Plan.new(root: with_sub_issue_count(@plan.root, nodes.size), nodes: nodes)
      end

      # @param draft [NodeDraft]
      # @return [Node] the draft as the node it becomes, over the existing node's marks when it rewrites one
      sig { params(draft: NodeDraft).returns(Node) }
      def proposed_node(draft)
        existing = draft.node && @plan.nodes.find { |node| node.ref == draft.node }
        labels = (existing&.labels || []) | (draft.manual? ? [Node::MANUAL_LABEL] : [])
        assignees = existing&.assignees || []
        assignees = [@champion] if assignees.empty? && draft.manual? && @champion
        Node.new(
          ref: @refs.fetch(draft.basename),
          title: draft.title,
          body: Body.parse(draft.issue_body(@refs), owner_repo: draft.repo),
          closure: existing&.closure,
          labels: labels,
          assignees: assignees,
          blocked_by: draft.blocked_by(@refs),
          pull_request: existing&.pull_request,
          parent: @plan.ref,
          sub_issue_count: existing&.sub_issue_count || 0,
          author: existing&.author || "",
          updated_at: existing&.updated_at,
        )
      end

      sig { params(node: Node, count: Integer).returns(Node) }
      def with_sub_issue_count(node, count)
        Node.new(
          ref: node.ref, title: node.title, body: node.body, closure: node.closure, labels: node.labels,
          assignees: node.assignees, blocked_by: node.blocked_by, pull_request: node.pull_request, parent: node.parent,
          sub_issue_count: count, author: node.author, updated_at: node.updated_at,
        )
      end
    end
  end
end
