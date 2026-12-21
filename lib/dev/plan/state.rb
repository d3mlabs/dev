# typed: strict
# frozen_string_literal: true

module Dev
  module Plan
    # A node's state, derived from GitHub's marks on every read and never
    # stored (plans#104's state table). The sealed vocabulary the snapshot
    # carries and every surface renders; the glyph column is the GitHub
    # panel's mapping (ai-flow#248), not dev's.
    #
    # | state       | fact                                                          |
    # |-------------|---------------------------------------------------------------|
    # | done        | closed as completed, or its PR merged; a sub-plan: every node done |
    # | no_changes  | closed as not planned — the node job found nothing to build   |
    # | built       | an open PR on `ai/<n>-…`                                       |
    # | running     | its run is in progress                                        |
    # | queued      | its run is queued — accepted by GitHub, waiting for a slot    |
    # | held        | the `held` label on the node or on its plan's root            |
    # | failed      | its latest run concluded failure                              |
    # | busy        | its latest run ended in the node job's `busy` exit            |
    # | blocked     | a blocker that is not done, not built and not closed as not planned |
    # | manual      | the `manual` label, open, nothing left to wait for            |
    # | ready       | open, unblocked, nothing dispatched: what the driver dispatches next |
    # | placeholder | the node's repo cannot run it (no stub, no runner) — the executor's verdict |
    class State < T::Enum
      extend T::Sig

      enums do
        Done = new("done")
        NoChanges = new("no_changes")
        Built = new("built")
        Running = new("running")
        Queued = new("queued")
        Held = new("held")
        Failed = new("failed")
        Busy = new("busy")
        Blocked = new("blocked")
        Manual = new("manual")
        Ready = new("ready")
        Placeholder = new("placeholder")
      end

      # Whether a node in this state lets its dependents proceed: finished
      # work, or an open PR the dependent stacks on — a blocker that is
      # *built* is a base, not a wait (plans#104, *the driver is
      # readiness-driven*).
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def satisfies_dependents?
        [Done, NoChanges, Built].include?(self)
      end

      # Whether the node's work is over: nothing will be dispatched for it
      # again.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def finished?
        [Done, NoChanges].include?(self)
      end
    end
  end
end
