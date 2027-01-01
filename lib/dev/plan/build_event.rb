# typed: strict
# frozen_string_literal: true

require "json"
require "pathname"
require "time"
require_relative "check"
require_relative "derivation"
require_relative "dispatch"
require_relative "driver_identity"
require_relative "issue_ref"
require_relative "node"
require_relative "read_meter"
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
    # terminal is narrower (`TerminalRow`, dev#1152). Nine kinds: `check`
    # (a finding of the validity rules), `dispatch` (a node's run started,
    # with its id and the driver's run when known), `state` (a node's
    # derived state with its `glyph`, and its `plan`), `wait` (the driver
    # holding until an instant, dev#1222), `pause` (the driver's paused
    # flag changed, dev#1225), `budget` (what the pass cost against the
    # hour, plans#136), `paced` (the tick stretched to what the hour's
    # remainder affords, plans#136), `rework` (a hand's `rework` label
    # lifted undispatched, dev#1351), `tally` (what the driver ends on). A surface
    # refuses a schema it does not know rather than guessing, and ignores
    # a kind it does not know under a schema it does: a board older than
    # its driver draws the rest.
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
      # How an instant is written on the stream: ISO 8601, UTC, to the second.
      INSTANT_FORMAT = "%Y-%m-%dT%H:%M:%SZ"
      # How the hour's reset is said to the operator: the wall clock's
      # hour and minute, since it is read against the clock, not the calendar.
      RESET_FORMAT = "%H:%M"

      # @return [String] the event's kind: `check`, `dispatch`, `state`, `wait`, `pause`, `budget`, `paced`, `rework`, `tally`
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

      # The terminal row's text, unwrapped whatever the terminal's width:
      # one line, or the row and its sublines joined by newlines.
      #
      # @param from [String] "owner/repo" refs are shortened against
      # @return [String]
      sig { params(from: String).returns(String) }
      def line(from:)
        row(from:).lines(nil).join("\n")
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

        # A dispatch is a leaf's pass, always (plans#139): `ref` is the
        # node and `plan` the plan it is a node of.
        sig { override.returns(T::Hash[String, T.untyped]) }
        def fields
          {
            "ref" => @dispatch.node.to_s,
            "plan" => @dispatch.plan.to_s,
            "id" => @dispatch.id,
            "driver_run" => @dispatch.driver_run,
            "run" => @run&.url,
            "bases" => @dispatch.bases,
            "dry" => @dry,
          }
        end

        # A dry row has no glyph and hangs at the margin.
        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          what = "#{@dispatch.node.relative_to(from)} of #{@dispatch.plan.relative_to(from)}"
          bases = @dispatch.bases.empty? ? "" : " on #{@dispatch.bases.join(", ")}"
          return TerminalRow.new(text: "would dispatch #{what}#{bases}", indent: 0) if @dry

          run = @run
          link = run&.page? ? " — #{run.url}" : ""
          TerminalRow.new(text: "{{v}} dispatched #{what}#{bases} — #{@dispatch.id}#{link}", indent: GLYPH_INDENT)
        end
      end

      # The driver holding still until an instant — GitHub's budget spent
      # (dev#1222): no pass until then, the runs in flight attended
      # meanwhile. Not a node's event: no `ref`.
      class Waiting < BuildEvent
        # @param plan [String] the scope the driver builds
        # @param until_at [Time] when the driver passes again
        # @param reason [String] what the driver was told
        sig { params(plan: String, until_at: Time, reason: String).void }
        def initialize(plan:, until_at:, reason:)
          super()
          @plan = plan
          @until_at = until_at
          @reason = reason
        end

        sig { override.returns(String) }
        def kind
          "wait"
        end

        sig { override.returns(T::Hash[String, T.untyped]) }
        def fields
          { "plan" => @plan, "until" => instant, "reason" => @reason }
        end

        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          TerminalRow.new(text: "{{i}} waiting until #{instant} — #{@reason}", indent: GLYPH_INDENT)
        end

        private

        # @return [String] the instant in UTC, to the second
        sig { returns(String) }
        def instant
          @until_at.utc.strftime(INSTANT_FORMAT)
        end
      end

      # The driver's `paused` flag changed (dev#1225): said on the pass
      # that first read the new value — paused, the pass derived and
      # reported and started nothing, as every pass will until the flag
      # lifts; driving, the pass dispatched what was ready. A driver is
      # driving until it says otherwise, so a stream without the event
      # is a driving driver's. Not a node's event: no `ref`.
      class Paused < BuildEvent
        # The two words a surface says for the flag.
        PAUSED_WORD = "paused"
        DRIVING_WORD = "driving"

        # @param plan [String] the scope the driver builds
        # @param paused [Boolean] the flag as the pass read it
        sig { params(plan: String, paused: T::Boolean).void }
        def initialize(plan:, paused:)
          super()
          @plan = plan
          @paused = paused
        end

        sig { override.returns(String) }
        def kind
          "pause"
        end

        sig { returns(T::Boolean) }
        def paused?
          @paused
        end

        sig { override.returns(T::Hash[String, T.untyped]) }
        def fields
          { "plan" => @plan, "paused" => @paused }
        end

        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          text = @paused ? "#{PAUSED_WORD} — every pass derives and reports, nothing dispatched" : "#{DRIVING_WORD} — the ready nodes dispatch"
          TerminalRow.new(text: "{{i}} #{text}", indent: GLYPH_INDENT)
        end
      end

      # A hand's `rework` label the driver lifted undispatched (dev#1334,
      # dev#1351): the node's PR became a base — or went — between the
      # ask and the pass, so there is nothing to rework, and an ask is one
      # pass or none.
      class ReworkDropped < BuildEvent
        # @param node [Node] the node whose ask was dropped, its labels as
        #   the lift left them
        sig { params(node: Node).void }
        def initialize(node:)
          super()
          @node = node
        end

        sig { override.returns(String) }
        def kind
          "rework"
        end

        sig { override.returns(T::Hash[String, T.untyped]) }
        def fields
          open = @node.open_pull_request
          {
            "ref" => @node.ref.to_s,
            "plan" => (@node.parent || @node.ref).to_s,
            "dropped" => true,
            "pr" => open&.url,
            "standing" => open&.standing&.serialize,
          }
        end

        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          open = @node.open_pull_request
          why = open ? "its PR is #{open.standing.serialize} — #{open.url}" : "it has no open PR"
          TerminalRow.new(text: "{{i}} rework of #{@node.ref.relative_to(from)} dropped — #{why}", indent: GLYPH_INDENT)
        end
      end

      # What the pass cost against the login's hour (plans#136, *the meter
      # is the query's own `rateLimit`, tallied per pass*): the points its
      # reads spent, what the last answer said is left, and when the hour
      # resets — said once per pass, after the pass's states, never per
      # query. The board's footer carries the same line. Not a node's
      # event: no `ref`.
      class Budget < BuildEvent
        # What the line opens with, on the stream and in the footer.
        WORD = "budget"

        # @param plan [String] the scope the driver builds
        # @param budget [ReadMeter::Budget] the pass's cost, and the hour as GitHub last said it
        sig { params(plan: String, budget: ReadMeter::Budget).void }
        def initialize(plan:, budget:)
          super()
          @plan = plan
          @budget = budget
        end

        class << self
          extend T::Sig

          # The event back from its stream line — what a board's footer
          # prints from the last one the driver wrote.
          #
          # @param hash [Hash] the parsed `budget` event
          # @return [Budget]
          # @raise [KeyError, TypeError, ArgumentError] on an event of another shape
          sig { params(hash: T::Hash[String, T.untyped]).returns(Budget) }
          def from_h(hash)
            new(
              plan: hash.fetch("plan").to_s,
              budget: ReadMeter::Budget.new(
                cost: Integer(hash.fetch("cost")), remaining: Integer(hash.fetch("remaining")),
                resets_at: Time.iso8601(hash.fetch("resets_at").to_s).utc,
              ),
            )
          end
        end

        sig { override.returns(String) }
        def kind
          WORD
        end

        sig { override.returns(T::Hash[String, T.untyped]) }
        def fields
          { "plan" => @plan, "cost" => @budget.cost, "remaining" => @budget.remaining, "resets_at" => instant }
        end

        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          TerminalRow.new(text: "{{i}} #{caption}", indent: GLYPH_INDENT)
        end

        # The line as the footer carries it: `budget 4,120 left · this
        # pass 31 · resets 11:34`.
        #
        # @return [String]
        sig { returns(String) }
        def caption
          "#{WORD} #{grouped(@budget.remaining)} left · this pass #{grouped(@budget.cost)} · resets #{@budget.resets_at.getlocal.strftime(RESET_FORMAT)}"
        end

        private

        # @return [String] the reset in UTC, to the second — as `wait` says its instant
        sig { returns(String) }
        def instant
          @budget.resets_at.utc.strftime(INSTANT_FORMAT)
        end

        # @param points [Integer]
        # @return [String] the count with a comma every three digits: `4,120`
        sig { params(points: Integer).returns(String) }
        def grouped(points)
          points.to_s.gsub(/(\d)(?=(\d{3})+\z)/, '\1,')
        end
      end

      # The driver's tick stretched to what the hour's remainder affords
      # (plans#136, *pacing moves the next pass, never changes the pass*):
      # said on a pass after whose budget the next wait is longer than the
      # loop would otherwise take, with the tick it waits and the reset
      # the pacing holds to — a pass that waits its normal or idle tick
      # says nothing, so a stream without the event is an unpaced
      # driver's, and a board reads the last one until the next pass
      # speaks. The board's footer carries the word. Not a node's event:
      # no `ref`.
      class Paced < BuildEvent
        # What the line opens with, on the stream and in the footer.
        WORD = "paced"

        # @param plan [String] the scope the driver builds
        # @param tick [Integer] the seconds the driver waits before its next pass
        # @param resets_at [Time] when the hour's points are whole again, and the tick with them
        sig { params(plan: String, tick: Integer, resets_at: Time).void }
        def initialize(plan:, tick:, resets_at:)
          super()
          @plan = plan
          @tick = tick
          @resets_at = resets_at
        end

        class << self
          extend T::Sig

          # The event back from its stream line — what a board's footer
          # prints from the last one the driver wrote.
          #
          # @param hash [Hash] the parsed `paced` event
          # @return [Paced]
          # @raise [KeyError, TypeError, ArgumentError] on an event of another shape
          sig { params(hash: T::Hash[String, T.untyped]).returns(Paced) }
          def from_h(hash)
            new(plan: hash.fetch("plan").to_s, tick: Integer(hash.fetch("tick")), resets_at: Time.iso8601(hash.fetch("resets_at").to_s).utc)
          end
        end

        sig { override.returns(String) }
        def kind
          WORD
        end

        # @return [Integer] the seconds the driver waits before its next pass
        sig { returns(Integer) }
        attr_reader :tick

        sig { override.returns(T::Hash[String, T.untyped]) }
        def fields
          { "plan" => @plan, "tick" => @tick, "resets_at" => @resets_at.utc.strftime(INSTANT_FORMAT) }
        end

        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          TerminalRow.new(text: "{{i}} #{caption} — until the reset at #{@resets_at.getlocal.strftime(RESET_FORMAT)}", indent: GLYPH_INDENT)
        end

        # The word as the footer carries it: `paced 4 m`.
        #
        # @return [String]
        sig { returns(String) }
        def caption
          "#{WORD} #{duration}"
        end

        private

        # @return [String] the tick in the operator's units: `45 s`, `4 m`, `4 m 7 s`
        sig { returns(String) }
        def duration
          minutes, seconds = @tick.divmod(60)
          return "#{seconds} s" if minutes.zero?

          seconds.zero? ? "#{minutes} m" : "#{minutes} m #{seconds} s"
        end
      end

      # A node's derived state on one pass, with the plan it belongs to —
      # and its open PR, whatever the state (dev#1180; dev#1366), as a
      # `pull_request` object: ref, page, head, title, the mergeability
      # and checks GitHub read, and the standing they make with its
      # glyph, so a surface prints the PR's row from what it is handed.
      # A merged PR is the node's `done`: no object. A node the
      # rework rule judged (dev#1338) carries the verdict as `rework` —
      # the outcome, the passes spent, the cap, who took the PR — null
      # for any other. The marks the node carries (plans#133: `held`,
      # `failed`, and plans#128's `rework`, the hand's ask) are listed
      # as `marks`, and `rework_requested` says whether the ask is among
      # them. Every node carries its `driver` (plans#139, *the driver is
      # the assignee*; dev#1295): the login of the identity that drives
      # it, read from its assignees and its ancestors', null when nobody
      # does — so the stream says whose each node is. The driver is a
      # column, not a state: a `ready` node another identity drives is
      # `ready` on the stream as on every surface, and the driver that
      # starts nothing of it is read off `driver` alone.
      class NodeState < BuildEvent
        # What a PR's line under its node is set in by: one level, as a
        # sub-plan's nodes are on the board.
        PULL_REQUEST_INDENT = "  "

        # @param driver [DriverIdentity, nil] the identity driving the
        #   node, nil when none is assigned to it or any ancestor
        sig do
          params(node: Node, derived: Derivation::Derived, run: T.nilable(Run), external: T::Boolean, driver: T.nilable(DriverIdentity)).void
        end
        def initialize(node:, derived:, run:, external:, driver: nil)
          super()
          @node = node
          @derived = derived
          @run = run
          @external = external
          @driver = driver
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
            "pull_request" => pull_request&.to_h,
            "run" => @run&.url,
            "external" => @external,
            "sub_plan" => @node.plan?,
            # The sub-plan's node count as the store shows it — what the
            # board counts by until the sub-plan's own driver speaks (dev#1155).
            "nodes" => @node.sub_issue_count,
            "marks" => @node.marks,
            "rework_requested" => @node.rework_requested?,
            "rework" => @derived.rework&.to_h,
            "driver" => @driver&.login,
          }
        end

        # The row hangs under its title column — the state column, a
        # space, the ref, two spaces — as the graph's rows do; the reason
        # is a subline there, and the node's open PR a row under it, which
        # carries the PR's page in the node's stead.
        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          ref = @node.ref.relative_to(from)
          text = +"#{STATE_COLUMN.cell(state)} #{ref}  #{@node.title}"
          parent = @node.parent
          text << " (#{parent.relative_to(from)})" if @external && parent
          open = pull_request
          link = open ? @run&.url : (@node.pull_request&.url || @run&.url)
          text << " — #{link}" if link
          TerminalRow.new(
            text: text, indent: STATE_COLUMN.width + 1 + ref.size + 2, sublines: [@derived.reason(from: from)].compact,
            under: open ? [pull_request_row(open, from)] : [],
          )
        end

        private

        # @return [PullRequest, nil] the node's open PR, in every state (dev#1366); nil once it merged
        sig { returns(T.nilable(PullRequest)) }
        def pull_request
          @node.open_pull_request
        end

        # The PR's line under its node: set in by one level, the PR's
        # standing in the state column, then its ref and caption — title,
        # the workflow-patch notice when one waits (dev#1181), page.
        #
        # @param pull_request [PullRequest] an open PR
        # @param from [String] "owner/repo" refs are shortened against
        # @return [TerminalRow]
        sig { params(pull_request: PullRequest, from: String).returns(TerminalRow) }
        def pull_request_row(pull_request, from)
          ref = pull_request.ref.relative_to(from)
          cell = STATE_COLUMN.standing_cell(pull_request.standing)
          TerminalRow.new(
            text: "#{PULL_REQUEST_INDENT}#{cell} #{ref}  #{pull_request.caption}",
            indent: PULL_REQUEST_INDENT.size + STATE_COLUMN.width + 1 + ref.size + 2,
          )
        end
      end

      # What the driver ends on: each node of the reach that ended in a
      # state the operator acts on, by state — and, for a failed node
      # whose pass kept its worktree on this machine, where (dev#1143),
      # with the log its pass wrote beside it (dev#1155) — and, when the
      # driver was stopped (dev#1161), the nodes whose pass it ended
      # mid-flight, under `stopped`, the kept worktree and log beside
      # each as for a failed one — or, for a dispatched driver whose
      # runs are GitHub's, the nodes whose run continues there, under
      # `continuing` (dev#1213) — and, when the driver ends on an error
      # it did not expect, the error's message under `error`, so the
      # build's last word is never missing (dev#1222). The ready leaves
      # another identity drives, or nobody does, count as `driven_by`
      # beside the held (dev#1295): work under the scope this driver left
      # to them — a count the driver derives over the ready leaves, not
      # a state of theirs (plans#139, *the driver is a column, not a
      # state*).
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
        # Each counted state by its key.
        STATE_OF_KEY = T.let(COUNTED.invert.freeze, T::Hash[String, State])
        # The key of the ready leaves the driver does not drive — not a
        # state: the leaf's state is `ready`, its driver another's or nobody.
        DRIVEN_BY_KEY = "driven_by"
        # Every counted key, in the row's order: the states, the leaves
        # left to other drivers beside the held.
        COUNTED_KEYS = T.let(%w[built failed busy held driven_by not_planned manual].freeze, T::Array[String])
        # The key of the nodes a stopped driver ended mid-flight — not a
        # state: the node's state is what the last pass derived.
        STOPPED_KEY = "stopped"
        # The key of the nodes a stopped dispatched driver left running on
        # GitHub — not a state either: the run goes on without the driver.
        CONTINUING_KEY = "continuing"
        # Every key naming refs, in the row's order.
        REF_KEYS = T.let([*COUNTED_KEYS, STOPPED_KEY, CONTINUING_KEY].freeze, T::Array[String])
        # What the row calls a key when not the key itself.
        ROW_LABELS = T.let({ CONTINUING_KEY => "continuing on GitHub" }.freeze, T::Hash[String, String])
        # What the row opens with when something is counted.
        TALLY_PREFIX = "tally — "
        # What the row says when nothing is.
        NOTHING = "tally: nothing built, failed, busy, held, driven by, not planned or manual"
        # The key of the error a driver ended on, present only then.
        ERROR_KEY = "error"

        # @param plan [String] the scope the driver built
        # @param states [Hash{IssueRef => State}] every node of the reach, by its final state
        # @param driven_by [Array<IssueRef>] the ready leaves another identity drives, or nobody does
        # @param stopped [Array<IssueRef>] the nodes whose pass the driver ended on a stop
        # @param continuing [Array<IssueRef>] the nodes whose run a stopped driver left to GitHub
        # @param worktrees [Hash{IssueRef => Pathname}] the worktree each failed or stopped pass kept, by node
        # @param logs [Hash{IssueRef => Pathname}] the log each pass wrote on this machine, by node
        # @param error [String, nil] the message of the error the driver ended on; nil when it ended on its own
        sig do
          params(
            plan: String, states: T::Hash[IssueRef, State], driven_by: T::Array[IssueRef], stopped: T::Array[IssueRef],
            continuing: T::Array[IssueRef], worktrees: T::Hash[IssueRef, Pathname], logs: T::Hash[IssueRef, Pathname], error: T.nilable(String),
          ).void
        end
        def initialize(plan:, states:, driven_by: [], stopped: [], continuing: [], worktrees: {}, logs: {}, error: nil)
          super()
          @plan = plan
          @states = states
          @driven_by = driven_by
          @stopped = stopped
          @continuing = continuing
          @worktrees = worktrees
          @logs = logs
          @error = error
        end

        class << self
          extend T::Sig

          # The tally back from its stream line — what a watcher prints
          # once the driver it follows has written it (dev#1161).
          #
          # @param hash [Hash] the parsed `tally` event
          # @return [Tally]
          # @raise [KeyError, IssueRef::MalformedError] on an event of another shape
          sig { params(hash: T::Hash[String, T.untyped]).returns(Tally) }
          def from_h(hash)
            states = COUNTED.flat_map { |state, key| refs_in(hash, key).map { |ref| [ref, state] } }.to_h
            new(
              plan: hash.fetch("plan").to_s, states: states, driven_by: refs_in(hash, DRIVEN_BY_KEY), stopped: refs_in(hash, STOPPED_KEY),
              continuing: refs_in(hash, CONTINUING_KEY), worktrees: paths_in(hash, "worktrees"), logs: paths_in(hash, "logs"),
              error: T.cast(hash[ERROR_KEY], T.nilable(String)),
            )
          end

          private

          # @param hash [Hash] the event
          # @param key [String] a key holding refs
          # @return [Array<IssueRef>] the refs under it; none when the key is absent
          sig { params(hash: T::Hash[String, T.untyped], key: String).returns(T::Array[IssueRef]) }
          def refs_in(hash, key)
            T.cast(hash.fetch(key, []), T::Array[String]).map { |text| IssueRef.parse(text, default_repo: "") }
          end

          # @param hash [Hash] the event
          # @param key [String] a key holding paths by ref
          # @return [Hash{IssueRef => Pathname}] empty when the key is absent
          sig { params(hash: T::Hash[String, T.untyped], key: String).returns(T::Hash[IssueRef, Pathname]) }
          def paths_in(hash, key)
            T.cast(hash.fetch(key, {}), T::Hash[String, String]).to_h { |text, path| [IssueRef.parse(text, default_repo: ""), Pathname(path)] }
          end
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

        # @return [Array<IssueRef>] the ready leaves left to other drivers, or to nobody
        sig { returns(T::Array[IssueRef]) }
        attr_reader :driven_by

        # @return [Array<IssueRef>] the nodes whose pass a stop ended
        sig { returns(T::Array[IssueRef]) }
        attr_reader :stopped

        # @return [Array<IssueRef>] the nodes whose run a stop left to GitHub
        sig { returns(T::Array[IssueRef]) }
        attr_reader :continuing

        # @return [String, nil] the error the driver ended on, when it did
        sig { returns(T.nilable(String)) }
        attr_reader :error

        sig { override.returns(T::Hash[String, T.untyped]) }
        def fields
          counted = { "plan" => @plan }
            .merge(REF_KEYS.to_h { |key| [key, refs_under(key).map(&:to_s)] })
            .merge("worktrees" => @worktrees.to_h { |ref, path| [ref.to_s, path.to_s] })
            .merge("logs" => @logs.to_h { |ref, path| [ref.to_s, path.to_s] })
          error = @error
          error ? counted.merge(ERROR_KEY => error) : counted
        end

        # The row hangs under the first state's refs; the error, when
        # one, closes it.
        sig { override.params(from: String).returns(TerminalRow) }
        def row(from:)
          parts = REF_KEYS.filter_map do |key|
            refs = refs_under(key)
            "#{ROW_LABELS.fetch(key, key.tr("_", " "))}: #{refs.map { |ref| named_ref(ref, from) }.join(", ")}" unless refs.empty?
          end
          ended = @error ? " — #{ERROR_KEY}: #{@error}" : ""
          return TerminalRow.new(text: "#{NOTHING}#{ended}", indent: 0) if parts.empty?

          TerminalRow.new(text: "#{TALLY_PREFIX}#{parts.join(" · ")}#{ended}", indent: TALLY_PREFIX.size)
        end

        private

        # @param key [String] one of REF_KEYS
        # @return [Array<IssueRef>] the refs the key names
        # @raise [KeyError] a key that is none of them
        sig { params(key: String).returns(T::Array[IssueRef]) }
        def refs_under(key)
          case key
          when DRIVEN_BY_KEY then @driven_by
          when STOPPED_KEY then @stopped
          when CONTINUING_KEY then @continuing
          else refs(STATE_OF_KEY.fetch(key))
          end
        end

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
