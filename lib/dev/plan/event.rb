# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "issue_ref"
require_relative "run"

module Dev
  module Plan
    # What a relay hands the orchestrator (plans#121, *the orchestrator is
    # dev's; a relay delivers and interprets nothing*): one thing happened
    # to one node — a mark of the store's moved, or its pass did — or the
    # synthetic `Reconcile` over a repo's plans. An event is a trigger,
    # not a message: it names the node to look at, and `Orchestrator#handle`
    # believes nothing else in it, deriving the node's state from the
    # store and the executor — so a duplicate delivery costs a
    # derivation and a late one is harmless. The adapters parse GitHub's
    # payloads into these (`GitHubStore::Events`, `ActionsExecutor::Events`);
    # the core never reads a payload.
    #
    # The set is sealed: a relay that meets a shape not listed here hands
    # nothing on, and a handler that takes an `Event` answers them all.
    class Event
      extend T::Sig
      extend T::Helpers

      abstract!
      sealed!

      # An event of one node — the store's marks on it moved, or its pass
      # did — carrying the ref and nothing the handler believes.
      class NodeEvent < Event
        extend T::Helpers
        include Dev::ValueEquality::Derived

        abstract!
        sealed!

        # @return [IssueRef] the node the event is about
        sig { returns(IssueRef) }
        attr_reader :node_ref

        # @param node_ref [IssueRef]
        sig { params(node_ref: IssueRef).void }
        def initialize(node_ref:)
          super()
          @node_ref = node_ref
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [node_ref]
        end
      end

      # The issue was closed — as completed or as not planned; the
      # derivation reads which.
      class NodeClosed < NodeEvent; end

      # A closed issue was reopened.
      class NodeReopened < NodeEvent; end

      # A PR referencing the node for closing was opened — a pass's, or a hand's.
      class PullRequestOpened < NodeEvent; end

      # A PR referencing the node for closing was merged.
      class PullRequestMerged < NodeEvent; end

      # A `blocked_by` edge of the node was added or removed.
      class EdgeChanged < NodeEvent; end

      # The node gained or lost a sub-issue, or was placed under or
      # removed from a parent.
      class SubIssueChanged < NodeEvent; end

      # The `held` label was put on the node.
      class HoldSet < NodeEvent; end

      # The `held` label was taken off the node.
      class HoldLifted < NodeEvent; end

      # A login was assigned to the node — a driver handed the tree, or a human its ownership.
      class Assigned < NodeEvent; end

      # A login was unassigned from the node.
      class Unassigned < NodeEvent; end

      # The node's body or title was edited.
      class BodyEdited < NodeEvent; end

      # An event of a node's pass, as the executor saw it: carries the
      # dispatch id the run was started under beside the node.
      class ExecutorEvent < NodeEvent
        extend T::Helpers

        abstract!
        sealed!

        # @return [String] the dispatch id the run was started under
        sig { returns(String) }
        attr_reader :dispatch_id

        # @param node_ref [IssueRef]
        # @param dispatch_id [String]
        sig { params(node_ref: IssueRef, dispatch_id: String).void }
        def initialize(node_ref:, dispatch_id:)
          super(node_ref: node_ref)
          @dispatch_id = dispatch_id
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [node_ref, dispatch_id]
        end
      end

      # The pass's run was accepted and waits for a slot.
      class RunQueued < ExecutorEvent; end

      # The pass's run started.
      class RunStarted < ExecutorEvent; end

      # The pass's run ended, with how — said for the record: the
      # handler reads the node's mark and the executor's listing, never
      # the conclusion.
      class RunFinished < ExecutorEvent
        # @return [Run::Outcome] how the run ended
        sig { returns(Run::Outcome) }
        attr_reader :conclusion

        # @param node_ref [IssueRef]
        # @param dispatch_id [String]
        # @param conclusion [Run::Outcome]
        sig { params(node_ref: IssueRef, dispatch_id: String, conclusion: Run::Outcome).void }
        def initialize(node_ref:, dispatch_id:, conclusion:)
          super(node_ref: node_ref, dispatch_id: dispatch_id)
          @conclusion = conclusion
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [node_ref, dispatch_id, conclusion]
        end
      end

      # The synthetic event a relay raises on its own clock (plans#121,
      # *the reconcile is a synthetic event, run from one place*): every
      # active plan of the repo — open, assigned to the handling driver's
      # identity, not held — derived whole. How often a deployment needs
      # it is the relay's property, not the model's.
      class Reconcile < Event
        include Dev::ValueEquality::Derived

        # @return [String] "owner/repo" whose open plans are reconciled
        sig { returns(String) }
        attr_reader :owner_repo

        # @param owner_repo [String] "owner/repo"
        sig { params(owner_repo: String).void }
        def initialize(owner_repo:)
          super()
          @owner_repo = owner_repo
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [owner_repo]
        end
      end
    end
  end
end
