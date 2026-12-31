# typed: strict
# frozen_string_literal: true

require_relative "board_model"
require_relative "check"
require_relative "issue_ref"

module Dev
  module Plan
    # What a board reads off a driver's stream, and nothing else (dev#1280;
    # plans#135) — the one stream, since one driver drives the whole tree
    # and writes rows at every depth into it (plans#139): the hold the
    # driver announced, until its next pass speaks (dev#1222); whether
    # the driver is paused, as its last `pause` event said (dev#1225);
    # the check findings the driver said, by the node each names
    # (dev#1226); what the last pass cost against the hour, as its
    # `budget` event said, and the tick it stretched to, as its `paced`
    # event said, until its next pass speaks (plans#136); and the
    # driver's tally once written. Never a row: the rows are the model's,
    # derived over the pulled files — except for a record whose driver
    # predates them, whose rows are the stream's `state` events as the
    # board drew them before (`rows`). Events are the `dev-plan-build/1`
    # objects as the stream holds them: the board has no vocabulary of
    # its own, and a kind it does not know is left unread.
    class StreamFacts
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

      sig { void }
      def initialize
        @states = T.let({}, T::Hash[IssueRef, BoardModel::Row])
        @tally = T.let(nil, T.nilable(T::Hash[String, T.untyped]))
        @waiting = T.let(nil, T.nilable(T::Hash[String, T.untyped]))
        @budget = T.let(nil, T.nilable(T::Hash[String, T.untyped]))
        @paced = T.let(nil, T.nilable(T::Hash[String, T.untyped]))
        # A driver is driving until its stream says otherwise.
        @paused = T.let(false, T::Boolean)
        # The driver's findings as its last run of the checks said them,
        # and whether the last event applied was one of that run — false
        # once another event ended it.
        @findings = T.let([], T::Array[Finding])
        @checks_open = T.let(false, T::Boolean)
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

      # @return [Boolean] whether the driver is paused, as its last `pause` event said
      sig { returns(T::Boolean) }
      def paused?
        @paused
      end

      # One event of the driver's stream. A `state` event ends any hold or
      # pacing the driver announced, and is the node's row for a board
      # with no files to derive from; a `wait` is where the build is until
      # its next pass; a `pause` is its flag from now on; a `budget` is
      # what its last pass cost, until the next says; a `paced` is the
      # tick it waits, until its next pass speaks; a `tally` ends the
      # build. A kind the board does not know is left unread: a board
      # older than its driver draws the rest. A `check` is one finding of
      # the run the driver says before a pass: the run's findings stand
      # until the driver says a run again — the next replaces the last
      # whole, so a fixed finding goes with it.
      #
      # @param event [Hash] one object of the stream
      # @return [void]
      sig { params(event: T::Hash[String, T.untyped]).void }
      def apply(event)
        kind = event["event"]
        apply_check(event) if kind == "check"
        @checks_open = kind == "check"
        case kind
        when "state"
          row = BoardModel::Row.from_h(event)
          @states[row.ref] = row
          @waiting = nil
          @paced = nil
        when "wait" then @waiting = event
        when "pause" then @paused = event.fetch("paused") == true
        when "budget" then @budget = event
        when "paced" then @paced = event
        when "tally" then @tally = event
        end
      end

      # The rows as the stream last described them, in the order first
      # named — the orchestrator's, topological: the model of a record
      # whose driver predates the pulled files, and of none other.
      #
      # @return [Array<BoardModel::Row>]
      sig { returns(T::Array[BoardModel::Row]) }
      def rows
        @states.values
      end

      # @return [Array<Finding>] every finding standing, in the order said
      sig { returns(T::Array[Finding]) }
      attr_reader :findings

      # @param ref [IssueRef] a row's ref
      # @return [Array<Finding>] the findings about that node
      sig { params(ref: IssueRef).returns(T::Array[Finding]) }
      def findings_of(ref)
        findings.select { |finding| finding.ref == ref }
      end

      # The findings no row of the model carries — one about the graph,
      # or about a node the model has no row for (a plan's root, under a
      # driver that predates the pulled files): drawn under the title.
      #
      # @param model [BoardModel] whose rows place the findings
      # @return [Array<Finding>]
      sig { params(model: BoardModel).returns(T::Array[Finding]) }
      def unplaced_findings(model)
        findings.reject do |finding|
          ref = finding.ref
          ref && model.row(ref)
        end
      end

      # @return [Integer] how many findings standing are failures
      sig { returns(Integer) }
      def failures
        findings.count(&:failure?)
      end

      private

      # A finding onto the driver's run of the checks: the first of a run
      # replaces the run before.
      #
      # @param event [Hash] a `check` event
      # @return [void]
      sig { params(event: T::Hash[String, T.untyped]).void }
      def apply_check(event)
        @findings = [] unless @checks_open
        ref = event["ref"]
        @findings << Finding.new(
          level: Check::Level.deserialize(event.fetch("level")),
          ref: ref.nil? ? nil : parse_ref(ref),
          message: event.fetch("message").to_s,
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
