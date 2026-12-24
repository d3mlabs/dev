# typed: strict
# frozen_string_literal: true

module Dev
  module Plan
    # A node's state, derived from GitHub's marks on every read and never
    # stored (plans#104's state table). The sealed vocabulary the snapshot
    # carries and every surface renders. The glyph is the state's spelling
    # for humans and so the state's own (dev#1146): the terminal prints it,
    # the `graph --json` rows and the `build --json` `state` events carry
    # it, and a surface prints what it is handed — none keeps a table.
    #
    # | state       | glyph | fact                                                          |
    # |-------------|-------|---------------------------------------------------------------|
    # | done        | 🛠️    | closed as completed, or its PR merged; a sub-plan: every node done |
    # | no_changes  | ➖    | closed as not planned — the node job found nothing to build   |
    # | built       | 🛠️    | an open PR on `ai/<n>-…`                                       |
    # | running     | ⏳    | its run is in progress                                        |
    # | queued      | 🕒    | its run is queued — accepted by GitHub, waiting for a slot    |
    # | held        | ⏸️    | the `held` label on the node or on its plan's root            |
    # | failed      | ❌    | its latest run concluded failure                              |
    # | busy        | 🔒    | its latest run ended in the node job's `busy` exit            |
    # | blocked     | ⛔    | a blocker that is not done, not built and not closed as not planned |
    # | manual      | ✋    | the `manual` label, open, nothing left to wait for            |
    # | ready       | 🟢    | open, unblocked, nothing dispatched: what the driver dispatches next |
    # | placeholder | ⚠️    | the node's repo cannot run it (no stub, no runner) — the executor's verdict |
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

      # The state's glyph — plans#104's node-state table, the one mapping
      # every surface prints from. `done` and `built` share 🛠️: both are a
      # pass's PR, open or merged. Exhaustive by `T.absurd`, so a new state
      # cannot ship without one.
      #
      # @return [String] one emoji, a variation selector included where
      #   the glyph carries one (🛠️, ⏸️, ⚠️); done is ✅, the mark the
      #   node's comment ends on, and built keeps 🛠️ — the two read apart
      sig { returns(String) }
      def glyph
        case self
        when Done then "✅"
        when Built then "🛠️"
        when NoChanges then "➖"
        when Running then "⏳"
        when Queued then "🕒"
        when Held then "⏸️"
        when Failed then "❌"
        when Busy then "🔒"
        when Blocked then "⛔"
        when Manual then "✋"
        when Ready then "🟢"
        when Placeholder then "⚠️"
        else T.absurd(self)
        end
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
