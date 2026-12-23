# typed: strict
# frozen_string_literal: true

require "json"
require "pathname"
require_relative "check"
require_relative "derivation"
require_relative "dispatch"
require_relative "issue_ref"
require_relative "node"
require_relative "run"
require_relative "state"
require_relative "state_column"
require_relative "terminal_row"

module Dev
  module Plan
    # One event of the driver's stream (plans#104, *the panel is
    # everywhere for free*): what `dev plan build` says as it goes, as one
    # NDJSON line under `--json` — every line carrying `schema` — and as
    # one terminal row otherwise, wrapped under its title column when the
    # terminal is narrower (`TerminalRow`, dev#1152). Four kinds: `check`
    # (a finding of the validity rules), `dispatch` (a node's run started,
    # with its id and the driver's run when known), `state` (a node's
    # derived state with its `glyph`, and its `plan`), `tally` (what the
    # driver ends on). A surface refuses a schema it does not know rather
    # than guessing.
    class BuildEvent
      extend T::Sig
      extend T::Helpers

      abstract!
      sealed!

      SCHEMA = "dev-plan-build/1"
      # The state column a `state` line opens with — the graph renderer's,
      # so a node's line reads the same in `graph` and in `build`. One
      # stateless instance for every event, since an event is a value the
      # orchestrator mints per pass and carries no collaborators.
      STATE_COLUMN = StateColumn.new.freeze
      # Where a row that opens with a glyph (`{{v}}`, `{{x}}`, `{{i}}`)
      # hangs its continuations: under the word after the glyph.
      GLYPH_INDENT = 2

      # @return [String] the event's kind: `check`, `dispatch`, `state`, `tally`
      sig { abstract.returns(String) }
      def kind; end

      # @return [Hash] the event's own fields, JSON-ready
      sig { abstract.returns(T::Hash[String, T.untyped]) }
      def fields; end

      # The terminal row, Ui markup included, with the column its
      # continuations hang under.
      #
      # @param from [String] "owner/repo" refs are shortened against
      # @return [TerminalRow]
      sig { abstract.params(from: String).returns(TerminalRow) }
      def row(from:); end

      # The terminal row's text, one line whatever the terminal's width.
      #
      # @param from [String] "owner/repo" refs are shortened against
      # @return [String]
      sig { params(from: String).returns(String) }
      def line(from:)
        row(from:).text
      end

      # @return [Hash] the NDJSON line's object: schema, kind, fields
      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        { "schema" => SCHEMA, "event" => kind }.merge(fields)
      end

      # @return [String] one NDJSON line, newline-terminated
      sig { returns(String) }
      def json
        "#{JSON.generate(to_h)}\n"
      end

      # A finding of the validity rules, before anything runs.
      class CheckFinding < BuildEvent
        sig { params(check: Check, plan: String).void }
        def initialize(check:, plan:)
          super()
          @check = check
          @plan = plan
        end

        sig { override.returns(String) }
        def kind
          "check"
        end

        sig { override.returns(T::Hash[String, T.untyped]) }
        def fields
          { "plan" => @plan, "level" => @check.level.serialize, "ref" => @check.ref&.to_s, "message" => @check.message }
        end

        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          glyph = @check.failure? ? "{{x}}" : "{{i}}"
          ref = @check.ref
          text = "#{glyph} #{@check.level.serialize}: #{ref ? "#{ref.relative_to(from)} " : ""}#{@check.message}"
          TerminalRow.new(text: text, indent: GLYPH_INDENT)
        end
      end

      # A node's run started — or, under `--dry`, would have.
      class Dispatched < BuildEvent
        sig { params(dispatch: Dispatch, run: T.nilable(Run), dry: T::Boolean).void }
        def initialize(dispatch:, run:, dry:)
          super()
          @dispatch = dispatch
          @run = run
          @dry = dry
        end

        sig { override.returns(String) }
        def kind
          "dispatch"
        end

        sig { override.returns(T::Hash[String, T.untyped]) }
        def fields
          {
            "ref" => ref.to_s,
            "plan" => @dispatch.plan.to_s,
            "id" => @dispatch.id,
            "driver_run" => @dispatch.driver_run,
            "run" => @run&.url,
            "sub_plan" => !@dispatch.node?,
            "bases" => @dispatch.bases,
            "dry" => @dry,
          }
        end

        # A dry row has no glyph and hangs at the margin.
        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          what = @dispatch.node? ? "#{ref.relative_to(from)} of #{@dispatch.plan.relative_to(from)}" : "#{ref.relative_to(from)}'s driver"
          bases = @dispatch.bases.empty? ? "" : " on #{@dispatch.bases.join(", ")}"
          return TerminalRow.new(text: "would dispatch #{what}#{bases}", indent: 0) if @dry

          run = @run
          link = run&.page? ? " — #{run.url}" : ""
          TerminalRow.new(text: "{{v}} dispatched #{what}#{bases} — #{@dispatch.id}#{link}", indent: GLYPH_INDENT)
        end

        private

        # @return [IssueRef] the node, or the plan for a driver
        sig { returns(IssueRef) }
        def ref
          @dispatch.node || @dispatch.plan
        end
      end

      # A node's derived state on one pass, with the plan it belongs to.
      class NodeState < BuildEvent
        sig { params(node: Node, derived: Derivation::Derived, run: T.nilable(Run), external: T::Boolean).void }
        def initialize(node:, derived:, run:, external:)
          super()
          @node = node
          @derived = derived
          @run = run
          @external = external
        end

        sig { override.returns(String) }
        def kind
          "state"
        end

        sig { returns(State) }
        def state
          @derived.state
        end

        sig { override.returns(T::Hash[String, T.untyped]) }
        def fields
          {
            "ref" => @node.ref.to_s,
            "plan" => (@node.parent || @node.ref).to_s,
            "title" => @node.title,
            "state" => state.serialize,
            "glyph" => state.glyph,
            "reason" => @derived.reason,
            "pr" => @node.pull_request&.url,
            "run" => @run&.url,
            "external" => @external,
            "sub_plan" => @node.sub_plan?,
            # The sub-plan's node count as the store shows it — what the
            # board counts by until the sub-plan's own driver speaks (dev#1155).
            "nodes" => @node.sub_issue_count,
          }
        end

        # The row hangs under its title column — the state column, a
        # space, the ref, two spaces — as the graph's rows do.
        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          ref = @node.ref.relative_to(from)
          text = +"#{STATE_COLUMN.cell(state)} #{ref}  #{@node.title}"
          parent = @node.parent
          text << " (#{parent.relative_to(from)})" if @external && parent
          reason = @derived.reason(from: from)
          text << " — #{reason}" if reason
          link = @node.pull_request&.url || @run&.url
          text << " — #{link}" if link
          TerminalRow.new(text: text, indent: STATE_COLUMN.width + 1 + ref.size + 2)
        end
      end

      # What the driver ends on: each node of the reach that ended in a
      # state the operator acts on, by state — and, for a failed node
      # whose pass kept its worktree on this machine, where (dev#1143),
      # with the log its pass wrote beside it (dev#1155).
      class Tally < BuildEvent
        # The states the tally names, in the order it names them, with
        # the key each takes in the JSON.
        COUNTED = T.let(
          {
            State::Built => "built",
            State::Failed => "failed",
            State::Busy => "busy",
            State::Held => "held",
            State::NoChanges => "not_planned",
            State::Manual => "manual",
          }.freeze,
          T::Hash[State, String],
        )
        # What the row opens with when something is counted.
        TALLY_PREFIX = "tally — "

        # @param plan [String] the scope the driver built
        # @param states [Hash{IssueRef => State}] every node of the reach, by its final state
        # @param worktrees [Hash{IssueRef => Pathname}] the worktree each failed pass kept, by node
        # @param logs [Hash{IssueRef => Pathname}] the log each pass wrote on this machine, by node
        sig do
          params(
            plan: String, states: T::Hash[IssueRef, State], worktrees: T::Hash[IssueRef, Pathname], logs: T::Hash[IssueRef, Pathname],
          ).void
        end
        def initialize(plan:, states:, worktrees: {}, logs: {})
          super()
          @plan = plan
          @states = states
          @worktrees = worktrees
          @logs = logs
        end

        sig { override.returns(String) }
        def kind
          "tally"
        end

        # @param state [State] one of COUNTED
        # @return [Array<IssueRef>] the nodes that ended in it
        sig { params(state: State).returns(T::Array[IssueRef]) }
        def refs(state)
          @states.select { |_ref, derived| derived == state }.keys
        end

        sig { override.returns(T::Hash[String, T.untyped]) }
        def fields
          { "plan" => @plan }
            .merge(COUNTED.to_h { |state, key| [key, refs(state).map(&:to_s)] })
            .merge("worktrees" => @worktrees.to_h { |ref, path| [ref.to_s, path.to_s] })
            .merge("logs" => @logs.to_h { |ref, path| [ref.to_s, path.to_s] })
        end

        # The row hangs under the first state's refs.
        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          parts = COUNTED.filter_map do |state, key|
            named = refs(state)
            "#{key.tr("_", " ")}: #{named.map { |ref| named_ref(ref, from) }.join(", ")}" unless named.empty?
          end
          return TerminalRow.new(text: "tally: nothing built, failed, busy, held, not planned or manual", indent: 0) if parts.empty?

          TerminalRow.new(text: "#{TALLY_PREFIX}#{parts.join(" · ")}", indent: TALLY_PREFIX.size)
        end

        private

        # @return [String] the ref — with the worktree its pass kept when
        #   one did, and the log the pass wrote beside it
        sig { params(ref: IssueRef, from: String).returns(String) }
        def named_ref(ref, from)
          worktree = @worktrees[ref]
          return ref.relative_to(from) unless worktree

          log = @logs[ref]
          "#{ref.relative_to(from)} (worktree: #{worktree}#{log ? ", log: #{log}" : ""})"
        end
      end
    end
  end
end
