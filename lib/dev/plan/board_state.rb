# typed: strict
# frozen_string_literal: true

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
    # its last `pause` event said (dev#1225); and the driver's tally
    # once written. Events are the `dev-plan-build/1` objects as the
    # stream holds them: the board has no vocabulary of its own.
    class BoardState
      extend T::Sig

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

      sig { void }
      def initialize
        @rows = T.let({}, T::Hash[IssueRef, Row])
        @sub_plan_dispatches = T.let({}, T::Hash[IssueRef, String])
        @tally = T.let(nil, T.nilable(T::Hash[String, T.untyped]))
        @waiting = T.let(nil, T.nilable(T::Hash[String, T.untyped]))
        # A driver is driving until its stream says otherwise.
        @paused = T.let(false, T::Boolean)
      end

      # @return [Hash, nil] the driver's tally event, once it wrote one
      sig { returns(T.nilable(T::Hash[String, T.untyped])) }
      attr_reader :tally

      # @return [Hash, nil] the driver's `wait` event, while no pass has spoken since
      sig { returns(T.nilable(T::Hash[String, T.untyped])) }
      attr_reader :waiting

      # @return [Hash{IssueRef => String}] each sub-plan's driver's dispatch id, by the sub-plan
      sig { returns(T::Hash[IssueRef, String]) }
      attr_reader :sub_plan_dispatches

      # @return [Boolean] whether the driver is paused, as its last `pause` event said
      sig { returns(T::Boolean) }
      def paused?
        @paused
      end

      # One event of a stream. A `state` event is the node's row from now
      # on, and the end of any hold the own driver announced; a sub-plan's
      # `dispatch` names its driver; a `wait` of the board's own driver is
      # where the build is until its next pass; a `pause` of the board's
      # own driver is its flag from now on; a `tally` of the board's own
      # driver ends the build. A child driver's hold, flag and tally are
      # that driver's, not this board's, and a `check` is said before the
      # board opens.
      #
      # @param event [Hash] one object of the stream
      # @param own [Boolean] whether the event is the board's own driver's (else a sub-plan driver's)
      # @return [void]
      sig { params(event: T::Hash[String, T.untyped], own: T::Boolean).void }
      def apply(event, own:)
        case event["event"]
        when "state"
          apply_state(event)
          @waiting = nil if own
        when "dispatch" then @sub_plan_dispatches[parse_ref(event.fetch("ref"))] = event.fetch("id") if event["sub_plan"]
        when "wait" then @waiting = event if own
        when "pause" then @paused = event.fetch("paused") == true if own
        when "tally" then @tally = event if own
        end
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
