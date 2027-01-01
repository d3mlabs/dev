# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"
require_relative "derivation"
require_relative "driver_identity"
require_relative "issue_ref"
require_relative "node"
require_relative "pull_request"
require_relative "reach"
require_relative "rework_rule"
require_relative "run"
require_relative "state"

module Dev
  module Plan
    # The board's model (plans#135, *the model is the plan's pulled files
    # behind the store port*; dev#1280): one row per member of the build
    # and one per plan a member belongs to, in the reach's order, each
    # the node as the store read it with the state derived over it and
    # its latest run — the same facts and the same derivation the
    # driver's pass reports, read off the pulled files and the run
    # records instead of the stream — and the driver's flag, read off
    # its record. Built whole, replaced whole when the driver's pass
    # refreshes the files; changed in between by one thing alone
    # (dev#1281): an act's readback — the labels the store answered
    # after a write, the flag the record read back — applied to the node
    # it concerns, the rows derived again over the reach as it then
    # stands, so the row an act changed reads as the next pass will read
    # it, in the same call. Never a guess: what is applied is what was
    # read back, never what the write asked. The rows make a containment
    # tree by each row's `plan`, each plan's root the top of its tree
    # (plans#135, *the plan's root is a row*; dev#1282): the ref's own
    # plan, a sub-plan under its parent, and under `--reach` each plan
    # the blockers led into, its nodes under it. A plan's progress and
    # the lull's count go through its rows, never beside them.
    #
    # A record whose driver predates the pulled files has no file to
    # derive from: its model is the stream's `state` events, each row as
    # the event carried it (`Row.from_h`), as the board drew before the
    # files were the model — no row for a plan's root, which the stream
    # never speaks a `state` for; and with no reach, a readback of labels
    # has nothing to derive over and changes no row.
    #
    # The model derives as the driver's pass derives (plans#139, *the
    # driver is the assignee*; dev#1300), and every row carries its
    # driver as the `state` event does — a column, not a state (*the
    # driver is a column, not a state*): a `ready` leaf is `ready` whoever
    # drives it, and the identity the record names decides only what the
    # board does with the row — one another identity drives, or nobody
    # does, is `anothers?`, dimmed and no break in a lull — and the same
    # fact read at the ref the build stands on is the board's `standing`:
    # driving the plan, observing another identity's, or looking at
    # nobody's. Observe mode is no flag — it is what every pass does when
    # the plan's driver is not the identity, and the footer reads it off
    # the model.
    class BoardModel
      extend T::Sig

      # How the board's driver stands to the plan it was opened on
      # (plans#139, *driving is claiming*; dev#1300), read off the driver
      # the reach derives for the ref the build stands on — its own
      # driving assignee, else its nearest ancestor's — against the
      # identity the driver drives as.
      class Standing < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        # The plan's driver; nil when nobody drives it — no driving
        # assignee on the ref or up its lineage — and `b` claims it.
        const :driver, T.nilable(DriverIdentity)
        # Whether the driver is another identity: the board observes —
        # every pass derives and draws the plan, lists the runs its
        # relays started, and starts nothing; `b` is theirs.
        const :observing, T::Boolean

        # @return [Boolean] whether nobody drives the plan
        sig { returns(T::Boolean) }
        def unowned?
          driver.nil?
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [driver, observing]
        end
      end

      # One node as the board draws it: the fields a `state` event carries
      # (`BuildEvent::NodeState#fields`), so a row derived here and a row
      # read off the stream are one shape.
      class Row < T::Struct
        extend T::Sig

        const :ref, IssueRef
        # The plan the node belongs to: its parent, when the board has it;
        # itself at the top of a tree — a plan the board follows.
        const :plan, IssueRef
        const :title, String
        const :state, State
        const :reason, T.nilable(String)
        # The node's PR, when it has one.
        const :pr, T.nilable(String)
        # The node's open PR (dev#1180): the row under the node's, in
        # every state of the node while the PR is open (dev#1366).
        const :pull_request, T.nilable(PullRequest)
        # The node's run, when it has one.
        const :run, T.nilable(String)
        # Outside the subtree being built: an upstream blocker.
        const :external, T::Boolean
        # The issue's sub-issue count as the store showed it: what makes
        # it a plan (`plan?`), and a plan's total while none of them is a row.
        const :nodes, Integer
        # The marks the node carries (`Node#marks`): `held`, `failed`,
        # the hand's `rework` ask (plans#128) — what the details screen
        # lists under the node.
        const :marks, T::Array[String], default: []
        # The identity driving the node (plans#139, *the driver is a
        # column, not a state*): its driving assignee, else its nearest
        # ancestor's; nil when nobody drives it.
        const :driver, T.nilable(DriverIdentity), default: nil

        class << self
          extend T::Sig

          # A node's row from what the store read and the derivation made
          # of it — the facts a pass puts on its `state` event.
          #
          # @param node [Node] as the store read it
          # @param plan [IssueRef] the plan it belongs to: its parent when the reach holds it, else itself
          # @param derived [Derivation::Derived] its state and reason
          # @param run [Run, nil] its latest run, when one is recorded
          # @param external [Boolean] whether it lies outside the subtree built
          # @param driver [DriverIdentity, nil] who drives it, as the reach derives it; nil for nobody
          # @return [Row]
          sig do
            params(node: Node, plan: IssueRef, derived: Derivation::Derived, run: T.nilable(Run), external: T::Boolean, driver: T.nilable(DriverIdentity))
              .returns(Row)
          end
          def of(node:, plan:, derived:, run:, external:, driver:)
            new(
              ref: node.ref,
              plan: plan,
              title: node.title,
              state: derived.state,
              reason: derived.reason,
              pr: node.pull_request&.url,
              pull_request: node.open_pull_request,
              run: run&.url,
              external: external,
              nodes: node.sub_issue_count,
              marks: node.marks,
              driver: driver,
            )
          end

          # A node's row as a `state` event carried it.
          #
          # @param event [Hash] one `state` object of the stream
          # @return [Row]
          # @raise [KeyError, IssueRef::MalformedError] on an event of another shape
          sig { params(event: T::Hash[String, T.untyped]).returns(Row) }
          def from_h(event)
            new(
              ref: parse_ref(event.fetch("ref")),
              plan: parse_ref(event.fetch("plan")),
              title: event.fetch("title").to_s,
              state: State.deserialize(event.fetch("state")),
              reason: event["reason"],
              pr: event["pr"],
              pull_request: event["pull_request"].nil? ? nil : PullRequest.from_h(event.fetch("pull_request")),
              run: event["run"],
              external: event["external"] == true,
              # The event's `sub_plan` is this count's sign: one fact, read once.
              nodes: Integer(event["nodes"] || 0),
              # A stream from before plans#128's label carries no `marks`.
              marks: Array(event["marks"]).map(&:to_s),
              # A stream from before dev#1295 carries no `driver`.
              driver: event["driver"].nil? ? nil : DriverIdentity.new(login: event.fetch("driver").to_s),
            )
          end

          private

          # @param text [String] a ref as the stream writes it, `owner/repo#n`
          # @return [IssueRef]
          sig { params(text: String).returns(IssueRef) }
          def parse_ref(text)
            IssueRef.parse(text, default_repo: "")
          end
        end

        # @return [String] the node's page: its issue (the PR's is its own row's; dev#1180)
        sig { returns(String) }
        def page
          ref.url
        end

        # Whether the issue is a plan of its own — has sub-issues —
        # `Node#plan?` as the row carries it: true of a plan's root as of
        # a sub-plan, what folds on the board and counts through its rows.
        #
        # @return [Boolean]
        sig { returns(T::Boolean) }
        def plan?
          nodes.positive?
        end

        # Whether the row is the top of a tree: a plan the board follows,
        # named as its own plan — the ref's plan, or one the blockers led
        # into — never a node under a row.
        #
        # @return [Boolean]
        sig { returns(T::Boolean) }
        def top?
          plan == ref
        end
      end

      # The states a lull's footer counts (dev#1232), in the order it
      # names them: what a pass derived and could not start — a PR to
      # merge, a failure, a hold, a human's turn, a missing checkout, a
      # blocker — each a mark made by hand away from moving.
      LULL_STATES = T.let(
        [State::Built, State::Failed, State::Held, State::Manual, State::Placeholder, State::Blocked].freeze, T::Array[State],
      )

      class << self
        extend T::Sig

        # The model derived over a reach: a row per member of the build
        # and per plan a member belongs to — the top of its tree — in the
        # reach's order, each node's state from the derivation over the
        # reach and the runs (plans#104, *every surface derives the same
        # answer*). The derivation already reads a node's hold from its
        # plan root's label, so the root's row needs no shape of its own
        # (plans#135).
        #
        # @param reach [Reach] the graph as the store now reads it
        # @param runs [Hash{IssueRef => Run}] each node's latest run
        # @param upstream [Boolean] whether the build is a `--reach` one, its members the upstream too
        # @param paused [Boolean] the driver's flag, as its record reads it
        # @param rework [ReworkRule, nil] the rule the driver derives `rework`
        #   by (dev#1338), as its record keeps it — so the board reads
        #   the same verdict; nil for a driver without one
        # @param identity [DriverIdentity, nil] the identity the driver
        #   drives as (dev#1300), as its record keeps it — what a row's
        #   driver is read against (`anothers?`) and the standing by; nil
        #   for a record from before the identity was kept, which dims no
        #   row and reads no standing
        # @return [BoardModel]
        sig do
          params(
            reach: Reach, runs: T::Hash[IssueRef, Run], upstream: T::Boolean, paused: T::Boolean, rework: T.nilable(ReworkRule),
            identity: T.nilable(DriverIdentity),
          ).returns(BoardModel)
        end
        def derive(reach:, runs:, upstream:, paused: false, rework: nil, identity: nil)
          new(
            rows: rows_of(reach, runs, upstream, rework), paused: paused, reach: reach, runs: runs, upstream: upstream, rework: rework,
            identity: identity,
          )
        end

        # @param reach [Reach] the graph as the store now reads it
        # @param runs [Hash{IssueRef => Run}] each node's latest run
        # @param upstream [Boolean] whether the build is a `--reach` one, its members the upstream too
        # @param rework [ReworkRule, nil] the driver's rework rule, if one
        # @return [Array<Row>] a row per member of the build, in the reach's order
        sig { params(reach: Reach, runs: T::Hash[IssueRef, Run], upstream: T::Boolean, rework: T.nilable(ReworkRule)).returns(T::Array[Row]) }
        def rows_of(reach, runs, upstream, rework = nil)
          derived = Derivation.new(reach: reach, runs: runs, rework: rework).call
          members = reach.members(upstream: upstream)
          tops = members.filter_map { |ref| reach.node(ref).parent }.uniq.select { |plan| reach.include?(plan) } - members
          reach.nodes.keys.select { |ref| members.include?(ref) || tops.include?(ref) }.map do |ref|
            node = reach.node(ref)
            parent = node.parent
            Row.of(
              node: node, plan: parent && reach.include?(parent) ? parent : ref, derived: derived.fetch(ref), run: runs[ref],
              external: reach.external?(ref), driver: reach.driver_of(ref),
            )
          end
        end
      end

      # @return [Boolean] whether the driver is paused, as its record last read back
      sig { returns(T::Boolean) }
      attr_reader :paused

      # @return [Reach, nil] the graph the rows derive from, every readback
      #   applied; nil for rows read off the stream, which carry no graph
      sig { returns(T.nilable(Reach)) }
      attr_reader :reach

      # @param rows [Array<Row>] every row, in the order the board lists them
      # @param paused [Boolean] the driver's flag, as its record reads it
      # @param reach [Reach, nil] the graph the rows derive from; nil for rows read off the stream, which a readback cannot re-derive
      # @param runs [Hash{IssueRef => Run}] each node's latest run, for the rows to derive again over
      # @param upstream [Boolean] whether the build is a `--reach` one
      # @param rework [ReworkRule, nil] the driver's rework rule, for the rows to derive again under
      # @param identity [DriverIdentity, nil] the identity the driver drives as, each row's driver read against it
      sig do
        params(
          rows: T::Array[Row], paused: T::Boolean, reach: T.nilable(Reach), runs: T::Hash[IssueRef, Run], upstream: T::Boolean,
          rework: T.nilable(ReworkRule), identity: T.nilable(DriverIdentity),
        ).void
      end
      def initialize(rows:, paused: false, reach: nil, runs: {}, upstream: false, rework: nil, identity: nil)
        @rows = T.let(index(rows), T::Hash[IssueRef, Row])
        @paused = paused
        @reach = reach
        @runs = runs
        @upstream = upstream
        @rework = rework
        @identity = identity
      end

      # How the board's driver stands to the plan (dev#1300): the driver
      # of the ref the build stands on, as the reach derives it, against
      # the identity — another identity's is observed, nobody's is
      # unowned, the identity's own is driven. Nothing to read it from
      # without a reach (rows read off the stream) or an identity (a
      # record from before it was kept): the board then stands as it did
      # before the rule.
      #
      # @return [Standing, nil] nil when the model cannot read it
      sig { returns(T.nilable(Standing)) }
      def standing
        reach = @reach
        identity = @identity
        root = reach&.root
        return nil if reach.nil? || identity.nil? || root.nil?

        driver = reach.driver_of(root)
        Standing.new(driver: driver, observing: !driver.nil? && driver != identity)
      end

      # Whether a row is not the board's driver's to start (plans#139,
      # *the driver is a column, not a state*): its driver is another
      # identity, or nobody — what the board dims, and what a lull does
      # not wait on. No row is, for a record from before the identity was
      # kept.
      #
      # @param row [Row]
      # @return [Boolean]
      sig { params(row: Row).returns(T::Boolean) }
      def anothers?(row)
        identity = @identity
        !identity.nil? && row.driver != identity
      end

      # The store's readback of a node's labels applied (dev#1281): the
      # node carries them in the reach, and every row is derived again
      # over it — a held node reads `held`, its dependents `blocked by
      # …` — as the driver's next pass will read them. Nothing changes
      # for a ref the rows do not derive over: one outside the reach, or
      # rows read off the stream.
      #
      # @param ref [IssueRef] the node written
      # @param labels [Array<String>] the labels the store answered after the write
      # @return [void]
      sig { params(ref: IssueRef, labels: T::Array[String]).void }
      def apply_labels(ref, labels)
        reach = @reach
        return if reach.nil? || !reach.include?(ref)

        applied = reach.with_node(reach.node(ref).with_labels(labels))
        @reach = applied
        @rows = index(self.class.rows_of(applied, @runs, @upstream, @rework))
      end

      # The store's readback of a node's assignees applied (plans#139,
      # *driving is claiming*): the node carries them in the reach, and
      # every row is derived again over it, so the board's driver column
      # reads the claim as the driver's next pass will. Nothing changes
      # for a ref the rows do not derive over.
      #
      # @param ref [IssueRef] the node written
      # @param assignees [Array<String>] the assignees the store answered after the write
      # @return [void]
      sig { params(ref: IssueRef, assignees: T::Array[String]).void }
      def apply_assignees(ref, assignees)
        reach = @reach
        return if reach.nil? || !reach.include?(ref)

        applied = reach.with_node(reach.node(ref).with_assignees(assignees))
        @reach = applied
        @rows = index(self.class.rows_of(applied, @runs, @upstream, @rework))
      end

      # The record's readback of the driver's flag applied (dev#1281).
      #
      # @param paused [Boolean] the flag as the record read it back after the write
      # @return [void]
      sig { params(paused: T::Boolean).void }
      def apply_paused(paused)
        @paused = paused
      end

      # @return [Array<Row>] every row, in order
      sig { returns(T::Array[Row]) }
      def rows
        @rows.values
      end

      # @param ref [IssueRef]
      # @return [Row, nil]
      sig { params(ref: IssueRef).returns(T.nilable(Row)) }
      def row(ref)
        @rows[ref]
      end

      # @return [Array<Row>] the rows at the top of a tree: each plan the
      #   board follows, and any row whose plan is no row
      sig { returns(T::Array[Row]) }
      def roots
        rows.select { |row| row.top? || !@rows.key?(row.plan) }
      end

      # @param ref [IssueRef] a row's ref
      # @return [Array<Row>] the rows whose plan it is, in order — itself never one
      sig { params(ref: IssueRef).returns(T::Array[Row]) }
      def children(ref)
        rows.select { |row| row.plan == ref && !row.top? }
      end

      # How far a sub-plan is: the children that let a dependent proceed
      # (done, closed as not planned, built on a PR that can merge), of
      # all of them — of the count the store showed while none is a row.
      #
      # @param ref [IssueRef] the sub-plan's ref
      # @return [Array(Integer, Integer)] done, total
      sig { params(ref: IssueRef).returns([Integer, Integer]) }
      def progress(ref)
        nodes = children(ref)
        total = nodes.empty? ? (row(ref)&.nodes || 0) : nodes.size
        [nodes.count { |row| satisfies_dependents?(row) }, total]
      end

      # @return [Boolean] whether a pass is under way on any row: what a stop would end (dev#1227)
      sig { returns(T::Boolean) }
      def in_flight?
        rows.any? { |row| row.state.in_flight? }
      end

      # Whether the driver is at a lull (dev#1232): no pass under way and
      # nothing ready for the next one — what an attended driver idles at.
      # Read through the rows a plan is counted by: a plan whose nodes
      # are all stuck derives `ready` for a driver that would start it,
      # and stands for nothing its nodes do not. A startable row another
      # identity drives, or nobody does, is not this driver's next pass
      # (plans#139): the lull holds over it.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def lull?
        counted.none? { |row| row.state.in_flight? || (row.state.startable? && !anothers?(row)) }
      end

      # What stands in the way at a lull: the nodes in each of
      # {LULL_STATES}, in that order, the states no node is in left out.
      #
      # @return [Hash{State => Integer}]
      sig { returns(T::Hash[State, Integer]) }
      def lull
        LULL_STATES.to_h { |state| [state, counted.count { |row| row.state == state }] }.reject { |_state, count| count.zero? }
      end

      private

      # The rows a count goes over: a plan with rows of its own — the top
      # of a tree, a sub-plan whose nodes are rows — is counted through
      # them, never beside them; one without is one row.
      #
      # @return [Array<Row>]
      sig { returns(T::Array[Row]) }
      def counted
        rows.reject { |row| row.plan? && !children(row.ref).empty? }
      end

      # @param rows [Array<Row>] every row, in order
      # @return [Hash{IssueRef => Row}] the rows by ref, in that order
      sig { params(rows: T::Array[Row]).returns(T::Hash[IssueRef, Row]) }
      def index(rows)
        rows.to_h { |row| [row.ref, row] }
      end

      # Whether a node lets a dependent proceed, the derivation's rule
      # read off what a row carries (dev#1180): finished, or built on a
      # PR that is a base — a built sub-plan through its children's.
      #
      # @param row [Row]
      # @return [Boolean]
      sig { params(row: Row).returns(T::Boolean) }
      def satisfies_dependents?(row)
        return true if row.state.finished?
        return false unless row.state == State::Built

        pull_request = row.pull_request
        return pull_request.base? if pull_request

        children(row.ref).all? { |child| satisfies_dependents?(child) }
      end
    end
  end
end
