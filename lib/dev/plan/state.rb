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
    # | no_changes  | ➖    | closed as not planned by a person — a pass never writes one (dev#1244) |
    # | built       | 🛠️    | an open PR on `ai/<n>-…`                                       |
    # | rework      | 🔁    | built on a 💥/❌ PR the driver reworks next: under `plan: rework:`'s cap, the branch's last commit its own (dev#1338) |
    # | running     | ⏳    | its run is in progress                                        |
    # | queued      | 🕒    | its run is queued — accepted by GitHub, waiting for a slot    |
    # | held        | ⏸️    | the `held` label on the node or on its plan's root            |
    # | failed      | ❌    | its latest run concluded failure                              |
    # | busy        | 🔒    | its latest run ended in the node job's `busy` exit            |
    # | unmarked    | ⌛    | a leaf whose latest run succeeded and whose mark — a PR, a completed closure — the store has yet to show (dev#1291) |
    # | blocked     | ⛔    | a blocker that is not done, not built and not closed as not planned |
    # | manual      | ✋    | the `manual` label, open, nothing left to wait for            |
    # | ready       | 🟢    | open, unblocked, nothing dispatched: ready for its driver, whoever that is — the same on every surface |
    # | placeholder | ⚠️    | the node's repo cannot run it (no stub, no runner) — the executor's verdict |
    #
    # A node's state is the node's own fact (plans#139, *the driver is a
    # column, not a state*): who drives it — the driving assignee on it
    # or its nearest ancestor — is a column beside the state on `graph`
    # and the board and the `driver` of every `state` event, never a
    # state of its own, and a driver starts the ready leaves it drives
    # as a filter over `ready`.
    class State < T::Enum
      extend T::Sig

      enums do
        Done = new("done")
        NoChanges = new("no_changes")
        Built = new("built")
        Rework = new("rework")
        Running = new("running")
        Queued = new("queued")
        Held = new("held")
        Failed = new("failed")
        Busy = new("busy")
        Unmarked = new("unmarked")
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
      #   node's comment ends on, and built keeps 🛠️ — the two read apart;
      #   unmarked is ⌛, the sand run through, beside running's ⏳
      sig { returns(String) }
      def glyph
        case self
        when Done then "✅"
        when Built then "🛠️"
        when Rework then "🔁"
        when NoChanges then "➖"
        when Running then "⏳"
        when Queued then "🕒"
        when Held then "⏸️"
        when Failed then "❌"
        when Busy then "🔒"
        when Unmarked then "⌛"
        when Blocked then "⛔"
        when Manual then "✋"
        when Ready then "🟢"
        when Placeholder then "⚠️"
        else T.absurd(self)
        end
      end

      # Whether the node's work is over: nothing will be dispatched for it
      # again. Whether a node lets its dependents proceed is the
      # derivation's question (`Derivation#satisfies_dependents?`): a
      # finished node does, a `built` one only through a PR that can merge
      # (dev#1180).
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def finished?
        [Done, NoChanges].include?(self)
      end

      # Whether a pass of the node is under way: dispatched and not yet
      # concluded — what a stop would end, what a drifting push refuses
      # over, what keeps the board's `q` from ending the driver (dev#1227).
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def in_flight?
        [Queued, Running].include?(self)
      end

      # Whether the driver's next pass starts the node: `ready` for its
      # first pass, `rework` (dev#1338) for a pass on its 💥/❌ PR — what
      # a lull has none of, and what a snapshot lists as ready.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def startable?
        [Ready, Rework].include?(self)
      end
    end
  end
end
