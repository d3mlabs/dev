# typed: strict
# frozen_string_literal: true

require_relative "check"
require_relative "issue_ref"
require_relative "pull_request"
require_relative "state"

module Dev
  module Plan
    # What a board knows, read off the driver's stream and nothing else
    # (dev#1155): one row per node the stream has spoken of, in the order
    # it first did — the orchestrator's, topological — each the node's
    # last `state` event; the rows as a containment tree by each row's
    # `plan`; the dispatch id of each sub-plan's driver, by which a board
    # finds the child's own stream; the hold the driver announced, until
    # its next pass speaks (dev#1222); whether the driver is paused, as
    # its last `pause` event said (dev#1225); the check findings each
    # driver said, by the node each names (dev#1226); what the last pass
    # cost against the hour, as its `budget` event said, and the tick it
    # stretched to, as its `paced` event said, until its next pass
    # speaks (plans#136); and
    # the driver's tally once written. Events are the `dev-plan-build/1`
    # objects as the stream holds them: the board has no vocabulary of
    # its own, and a kind it does not know is left unread.
    class BoardState
      extend T::Sig

      # One finding of the validity rules, as a `check` event carried it
      # (dev#1226; plans#133, *findings are rows, not a pane*): drawn as
      # a subline under the row its ref names, and in full on that node's
      # details.
      class Finding < T::Struct
        extend T::Sig

        # What a failure and a notice are drawn with on the board.
        FAILURE_GLYPH = "✗"
        NOTICE_GLYPH = "i"

        const :level, Check::Level
        # The issue the finding is about; nil for one about the graph.
        const :ref, T.nilable(IssueRef)
        const :message, String

        sig { returns(T::Boolean) }
        def failure?
          level == Check::Level::Failure
        end

        # @return [String] `✗` for a failure, `i` for a notice
        sig { returns(String) }
        def glyph
          failure? ? FAILURE_GLYPH : NOTICE_GLYPH
        end
      end

      # One node as the stream last described it.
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
        # A built node's open PR, as the stream described it (dev#1180):
        # the row under the node's.
        const :pull_request, T.nilable(PullRequest)
        # The node's run, when it has one.
        const :run, T.nilable(String)
        const :sub_plan, T::Boolean
        # Outside the subtree being built: an upstream blocker.
        const :external, T::Boolean
        # A sub-plan's node count as the store showed it.
        const :nodes, Integer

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

      sig { void }
      def initialize
        @rows = T.let({}, T::Hash[IssueRef, Row])
        @sub_plan_dispatches = T.let({}, T::Hash[IssueRef, String])
        @tally = T.let(nil, T.nilable(T::Hash[String, T.untyped]))
        @waiting = T.let(nil, T.nilable(T::Hash[String, T.untyped]))
        @budget = T.let(nil, T.nilable(T::Hash[String, T.untyped]))
        @paced = T.let(nil, T.nilable(T::Hash[String, T.untyped]))
        # A driver is driving until its stream says otherwise.
        @paused = T.let(false, T::Boolean)
        # Each driver's findings by the scope its `check` events name —
        # one driver, one scope — as its last run of them said; and the
        # scope whose run the last event applied belongs to, nil once
        # another event ended it.
        @checks = T.let({}, T::Hash[String, T::Array[Finding]])
        @checks_open = T.let(nil, T.nilable(String))
      end

      # @return [Hash, nil] the driver's tally event, once it wrote one
      sig { returns(T.nilable(T::Hash[String, T.untyped])) }
      attr_reader :tally

      # @return [Hash, nil] the driver's `wait` event, while no pass has spoken since
      sig { returns(T.nilable(T::Hash[String, T.untyped])) }
      attr_reader :waiting

      # @return [Hash, nil] the driver's last `budget` event, once a pass has said one
      sig { returns(T.nilable(T::Hash[String, T.untyped])) }
      attr_reader :budget

      # @return [Hash, nil] the driver's `paced` event, while no pass has spoken since
      sig { returns(T.nilable(T::Hash[String, T.untyped])) }
      attr_reader :paced

      # @return [Hash{IssueRef => String}] each sub-plan's driver's dispatch id, by the sub-plan
      sig { returns(T::Hash[IssueRef, String]) }
      attr_reader :sub_plan_dispatches

      # @return [Boolean] whether the driver is paused, as its last `pause` event said
      sig { returns(T::Boolean) }
      def paused?
        @paused
      end

      # One event of a stream. A `state` event is the node's row from now
      # on, and the end of any hold or pacing the own driver announced; a
      # sub-plan's `dispatch` names its driver; a `wait` of the board's
      # own driver is where the build is until its next pass; a `pause` of
      # the board's own driver is its flag from now on; a `budget` of the
      # board's own driver is what its last pass cost, until the next
      # says; a `paced` of the board's own driver is the tick it waits,
      # until its next pass speaks; a `tally` of the board's own driver
      # ends the build. A child driver's hold, flag, budget, pacing and
      # tally are that driver's, not this board's. A kind the board does
      # not know is left unread: a board older than its driver draws the
      # rest. A `check` is one finding of the
      # run its driver says before a pass: the run's findings stand,
      # whichever driver said them, until that driver says a run again —
      # the next replaces the last whole, so a fixed finding goes with
      # it.
      #
      # @param event [Hash] one object of the stream
      # @param own [Boolean] whether the event is the board's own driver's (else a sub-plan driver's)
      # @return [void]
      sig { params(event: T::Hash[String, T.untyped], own: T::Boolean).void }
      def apply(event, own:)
        kind = event["event"]
        apply_check(event) if kind == "check"
        @checks_open = nil unless kind == "check"
        case kind
        when "state"
          apply_state(event)
          @waiting = nil if own
          @paced = nil if own
        when "dispatch" then @sub_plan_dispatches[parse_ref(event.fetch("ref"))] = event.fetch("id") if event["sub_plan"]
        when "wait" then @waiting = event if own
        when "pause" then @paused = event.fetch("paused") == true if own
        when "budget" then @budget = event if own
        when "paced" then @paced = event if own
        when "tally" then @tally = event if own
        end
      end

      # @return [Array<Finding>] every finding standing, in the order said
      sig { returns(T::Array[Finding]) }
      def findings
        @checks.values.flatten
      end

      # @param ref [IssueRef] a row's ref
      # @return [Array<Finding>] the findings about that node
      sig { params(ref: IssueRef).returns(T::Array[Finding]) }
      def findings_of(ref)
        findings.select { |finding| finding.ref == ref }
      end

      # The findings no row carries — a plan's root, which is no row of
      # its own build, and one about the graph: drawn under the title.
      #
      # @return [Array<Finding>]
      sig { returns(T::Array[Finding]) }
      def unplaced_findings
        findings.reject do |finding|
          ref = finding.ref
          ref && @rows.key?(ref)
        end
      end

      # @return [Integer] how many findings standing are failures
      sig { returns(Integer) }
      def failures
        findings.count(&:failure?)
      end

      # @return [Boolean] whether a pass is under way on any row, as the
      #   stream last described it: what a stop would end (dev#1227)
      sig { returns(T::Boolean) }
      def in_flight?
        rows.any? { |row| row.state.in_flight? }
      end

      # Whether the driver is at a lull (dev#1232): no pass under way and
      # nothing ready for the next one, as the stream last described the
      # rows — what an attended driver idles at.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def lull?
        rows.none? { |row| row.state.in_flight? || row.state == State::Ready }
      end

      # What stands in the way at a lull: the nodes in each of
      # {LULL_STATES}, in that order, the states no node is in left out.
      # A sub-plan whose own driver has named its nodes is counted through
      # them, not beside them; one whose driver has not is one row.
      #
      # @return [Hash{State => Integer}]
      sig { returns(T::Hash[State, Integer]) }
      def lull
        counted = rows.reject { |row| row.sub_plan && !children(row.ref).empty? }
        LULL_STATES.to_h { |state| [state, counted.count { |row| row.state == state }] }.reject { |_state, count| count.zero? }
      end

      # @return [Array<Row>] every row, in the order the stream first named it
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
      # @return [Array<Row>] the rows whose plan it is, in stream order
      sig { params(ref: IssueRef).returns(T::Array[Row]) }
      def children(ref)
        rows.select { |row| row.plan == ref }
      end

      # How far a sub-plan is: the children that let a dependent proceed
      # (done, closed as not planned, built on a PR that can merge), of
      # all of them — of the count the store showed while its driver has
      # named none.
      #
      # @param ref [IssueRef] the sub-plan's ref
      # @return [Array(Integer, Integer)] done, total
      sig { params(ref: IssueRef).returns([Integer, Integer]) }
      def progress(ref)
        nodes = children(ref)
        total = nodes.empty? ? (row(ref)&.nodes || 0) : nodes.size
        [nodes.count { |row| satisfies_dependents?(row) }, total]
      end

      private

      # Whether a node lets a dependent proceed, the derivation's rule
      # read off what the stream carries (dev#1180): finished, or built
      # on a PR that is a base — a built sub-plan through its children's.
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

      # A finding onto its driver's run: the first of a run replaces the
      # run before.
      #
      # @param event [Hash] a `check` event
      # @return [void]
      sig { params(event: T::Hash[String, T.untyped]).void }
      def apply_check(event)
        scope = event.fetch("plan").to_s
        @checks[scope] = [] unless @checks_open == scope
        @checks_open = scope
        ref = event["ref"]
        T.must(@checks[scope]) << Finding.new(
          level: Check::Level.deserialize(event.fetch("level")),
          ref: ref.nil? ? nil : parse_ref(ref),
          message: event.fetch("message").to_s,
        )
      end

      # @param event [Hash] a `state` event
      # @return [void]
      sig { params(event: T::Hash[String, T.untyped]).void }
      def apply_state(event)
        ref = parse_ref(event.fetch("ref"))
        @rows[ref] = Row.new(
          ref: ref,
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

      # @param text [String] a ref as the stream writes it, `owner/repo#n`
      # @return [IssueRef]
      sig { params(text: String).returns(IssueRef) }
      def parse_ref(text)
        IssueRef.parse(text, default_repo: "")
      end
    end
  end
end
