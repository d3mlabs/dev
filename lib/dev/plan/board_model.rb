# typed: strict
# frozen_string_literal: true

require_relative "derivation"
require_relative "issue_ref"
require_relative "node"
require_relative "pull_request"
require_relative "reach"
require_relative "run"
require_relative "state"

module Dev
  module Plan
    # The board's model (plans#135, *the model is the plan's pulled files
    # behind the store port*; dev#1280): one row per member of the build,
    # in the reach's order, each the node as the store read it with the
    # state derived over it and its latest run — the same facts and the
    # same derivation the driver's pass reports, read off the pulled
    # files and the run records instead of the stream. A value: built
    # whole, replaced whole when the driver's pass refreshes the files.
    # The rows make a containment tree by each row's `plan`; a sub-plan's
    # progress is counted through its rows.
    #
    # A record whose driver predates the pulled files has no file to
    # derive from: its model is the stream's `state` events, each row as
    # the event carried it (`Row.from_h`), as the board drew before the
    # files were the model.
    class BoardModel
      extend T::Sig

      # One node as the board draws it: the fields a `state` event carries
      # (`BuildEvent::NodeState#fields`), so a row derived here and a row
      # read off the stream are one shape.
      class Row < T::Struct
        extend T::Sig

        const :ref, IssueRef
        # The plan the node belongs to: its parent row, when that is a row.
        const :plan, IssueRef
        const :title, String
        const :state, State
        const :reason, T.nilable(String)
        # The node's PR, when it has one.
        const :pr, T.nilable(String)
        # A built node's open PR (dev#1180): the row under the node's.
        const :pull_request, T.nilable(PullRequest)
        # The node's run, when it has one.
        const :run, T.nilable(String)
        const :sub_plan, T::Boolean
        # Outside the subtree being built: an upstream blocker.
        const :external, T::Boolean
        # A sub-plan's node count as the store showed it.
        const :nodes, Integer

        class << self
          extend T::Sig

          # A node's row from what the store read and the derivation made
          # of it — the facts a pass puts on its `state` event.
          #
          # @param node [Node] as the store read it
          # @param derived [Derivation::Derived] its state and reason
          # @param run [Run, nil] its latest run, when one is recorded
          # @param external [Boolean] whether it lies outside the subtree built
          # @return [Row]
          sig { params(node: Node, derived: Derivation::Derived, run: T.nilable(Run), external: T::Boolean).returns(Row) }
          def of(node:, derived:, run:, external:)
            new(
              ref: node.ref,
              plan: node.parent || node.ref,
              title: node.title,
              state: derived.state,
              reason: derived.reason,
              pr: node.pull_request&.url,
              # A merged PR is the node's `done`: no row of its own.
              pull_request: derived.state == State::Built ? node.pull_request : nil,
              run: run&.url,
              sub_plan: node.sub_plan?,
              external: external,
              nodes: node.sub_issue_count,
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
              sub_plan: event["sub_plan"] == true,
              external: event["external"] == true,
              nodes: Integer(event["nodes"] || 0),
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

        # The model derived over a reach: a row per member of the build,
        # in the reach's order, each node's state from the derivation
        # over the reach and the runs (plans#104, *every surface derives
        # the same answer*).
        #
        # @param reach [Reach] the graph as the store now reads it
        # @param runs [Hash{IssueRef => Run}] each node's latest run
        # @param upstream [Boolean] whether the build is a `--reach` one, its members the upstream too
        # @return [BoardModel]
        sig { params(reach: Reach, runs: T::Hash[IssueRef, Run], upstream: T::Boolean).returns(BoardModel) }
        def derive(reach:, runs:, upstream:)
          derived = Derivation.new(reach: reach, runs: runs).call
          rows = reach.members(upstream: upstream).map do |ref|
            Row.of(node: reach.node(ref), derived: derived.fetch(ref), run: runs[ref], external: reach.external?(ref))
          end
          new(rows: rows)
        end
      end

      # @param rows [Array<Row>] every row, in the order the board lists them
      sig { params(rows: T::Array[Row]).void }
      def initialize(rows:)
        @rows = T.let(rows.to_h { |row| [row.ref, row] }, T::Hash[IssueRef, Row])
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

      # @return [Array<Row>] the rows whose plan is no row: the top of the tree
      sig { returns(T::Array[Row]) }
      def roots
        rows.reject { |row| @rows.key?(row.plan) }
      end

      # @param ref [IssueRef] a row's ref
      # @return [Array<Row>] the rows whose plan it is, in order
      sig { params(ref: IssueRef).returns(T::Array[Row]) }
      def children(ref)
        rows.select { |row| row.plan == ref }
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
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def lull?
        rows.none? { |row| row.state.in_flight? || row.state == State::Ready }
      end

      # What stands in the way at a lull: the nodes in each of
      # {LULL_STATES}, in that order, the states no node is in left out.
      # A sub-plan with rows of its own is counted through them, not
      # beside them; one without is one row.
      #
      # @return [Hash{State => Integer}]
      sig { returns(T::Hash[State, Integer]) }
      def lull
        counted = rows.reject { |row| row.sub_plan && !children(row.ref).empty? }
        LULL_STATES.to_h { |state| [state, counted.count { |row| row.state == state }] }.reject { |_state, count| count.zero? }
      end

      private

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
