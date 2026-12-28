# typed: strict
# frozen_string_literal: true

require_relative "board"
require_relative "board_state"
require_relative "build_event"
require_relative "build_record"
require_relative "display_width"
require_relative "issue_ref"
require_relative "state_column"

module Dev
  module Plan
    # The board as lines (dev#1155): a pure function of the rows, the
    # board's folds, focus and scroll, and the screen's width and
    # height — one line per cell row, the first the title, the last the
    # keys, the one above it the tally as footer (or where the build is),
    # the rows between in `graph`'s columns: the state cell, the ref, the
    # title, a sub-plan's `N of M`, the reason, the link — each row cut
    # to the width, never wrapped, since a wrapped row would push the
    # ones below off the screen. The log view is the same shape over a
    # pass's output: the last lines that fit.
    class BoardRenderer
      extend T::Sig

      FOCUSED = "❯ "
      UNFOCUSED = "  "
      EXPANDED = "▾ "
      COLLAPSED = "▸ "
      LEAF = "  "
      # What each level of the tree is set in by.
      INDENT = "  "
      BOARD_KEYS = "↑↓ move · ⏎ open · ← → fold · o open link · q detach"
      LOG_KEYS = "esc back to the board · q detach"
      # The lines of a screen that are not rows: the title, the footer, the keys.
      CHROME = 3
      # What the footer says before the driver's tally: the driver's
      # execution state (dev#1225) — driving, or paused until the flag
      # lifts (`b` on the board, dev#1226).
      DRIVING = BuildEvent::Paused::DRIVING_WORD
      PAUSED = T.let("#{BuildEvent::Paused::PAUSED_WORD} — nothing dispatched until b".freeze, String)
      ABANDONED = "abandoned — the driver died without a tally"
      # Where a pass's log is shown before the pass wrote anything.
      NO_LOG = "(no output yet)"

      # @param state_column [StateColumn] the state cell, `graph`'s
      sig { params(state_column: StateColumn).void }
      def initialize(state_column: StateColumn.new)
        @state_column = state_column
      end

      # @param height [Integer] the screen's rows
      # @return [Integer] the rows left for entries
      sig { params(height: Integer).returns(Integer) }
      def rows_height(height)
        [height - CHROME, 1].max
      end

      # @param entry [Board::Entry]
      # @return [Integer] the screen rows the entry takes: its line, and its reason's under it
      sig { params(entry: Board::Entry).returns(Integer) }
      def entry_height(entry)
        entry.row.reason && !entry.pull_request? ? 2 : 1
      end

      # The board.
      #
      # @param state [BoardState]
      # @param board [Board] folds, focus, scroll — the scroll as given, the caller having settled it
      # @param from [String] "owner/repo" refs are shortened against
      # @param title [String] the first line
      # @param status [BuildRecord::Status] where the driver is, for the footer
      # @param width [Integer] the screen's columns
      # @param height [Integer] the screen's rows
      # @return [Array<String>] exactly `height` lines, each at most `width` cells
      sig do
        params(
          state: BoardState, board: Board, from: String, title: String, status: BuildRecord::Status, width: Integer, height: Integer,
        ).returns(T::Array[String])
      end
      def lines(state, board, from:, title:, status:, width:, height:)
        shown = board.entries(state)
        ref_width = shown.map { |entry| entry.ref.relative_to(from).size }.max || 0
        focus = board.current(state)&.ref
        page = shown.drop(board.scroll).take(rows_height(height))
        rows = page.flat_map do |entry|
          next pull_request_lines(entry, from, ref_width, focused: entry.ref == focus) if entry.pull_request?

          expanded = board.expanded.include?(entry.row.ref) && !state.children(entry.row.ref).empty?
          entry_lines(state, entry, from, ref_width, focused: entry.ref == focus, expanded: expanded)
        end
        frame(title, rows, footer(state, status, from), BOARD_KEYS, width: width, height: height)
      end

      # A pass's log: its last lines that fit, following as it grows.
      #
      # @param title [String] the first line
      # @param text [String] the log so far
      # @param width [Integer]
      # @param height [Integer]
      # @return [Array<String>] exactly `height` lines
      sig { params(title: String, text: String, width: Integer, height: Integer).returns(T::Array[String]) }
      def log_lines(title:, text:, width:, height:)
        shown = text.empty? ? [NO_LOG] : text.lines(chomp: true).map { |line| line.split("\r").last || "" }
        frame(title, shown.last(rows_height(height)), "", LOG_KEYS, width: width, height: height)
      end

      private

      # The lines of a screen: title, rows padded to the rows' height, footer, keys — each cut to width.
      #
      # @param title [String]
      # @param rows [Array<String>]
      # @param footer [String]
      # @param keys [String]
      # @param width [Integer]
      # @param height [Integer]
      # @return [Array<String>]
      sig { params(title: String, rows: T::Array[String], footer: String, keys: String, width: Integer, height: Integer).returns(T::Array[String]) }
      def frame(title, rows, footer, keys, width:, height:)
        body = rows.take(rows_height(height))
        body += [""] * (rows_height(height) - body.size)
        [title, *body, footer, keys].take([height, 1].max).map { |line| DisplayWidth.fit(line, width) }
      end

      # One entry's lines: the focus mark, the tree indent, the fold mark,
      # then `graph`'s columns; the reason, when there is one, a subline
      # at the title column behind ↳, as `graph` sets it.
      #
      # @param state [BoardState]
      # @param entry [Board::Entry]
      # @param from [String]
      # @param ref_width [Integer] the ref column's width, over the rows shown
      # @param focused [Boolean] whether it is the focused row
      # @param expanded [Boolean] whether its children are shown under it
      # @return [Array<String>] as many as `entry_height`
      sig do
        params(state: BoardState, entry: Board::Entry, from: String, ref_width: Integer, focused: T::Boolean, expanded: T::Boolean)
          .returns(T::Array[String])
      end
      def entry_lines(state, entry, from, ref_width, focused:, expanded:)
        row = entry.row
        lead = "#{focused ? FOCUSED : UNFOCUSED}#{INDENT * entry.depth}#{fold_mark(row, expanded:)}"
        text = +"#{lead}#{@state_column.cell(row.state)} #{row.ref.relative_to(from).ljust(ref_width)}  #{row.title}"
        text << " (#{row.plan.relative_to(from)})" if row.external && state.row(row.plan).nil?
        text << " — #{progress(state, row)}" if row.sub_plan
        link = row.pull_request ? row.run : (row.pr || row.run)
        text << " — #{link}" if link
        reason = row.reason
        return [text] unless reason

        title_column = lead.size + @state_column.width + 1 + ref_width + 2
        [text, "#{" " * title_column}#{TerminalRow::SUBLINE_MARK}#{reason}"]
      end

      # The PR row under a built node (dev#1180): one level in from the
      # node, the PR's standing in the state column — 🧩 a workflow patch
      # awaiting an operator's push (dev#1181), ⏳ while checks run or
      # GitHub has yet to say whether it merges, ❌ conflicting or a check
      # failed, ✋ mergeable and green — then the PR's ref and caption:
      # title, the patch's notice when one waits, page. The line carries
      # the PR's page in the node's stead.
      #
      # @param entry [Board::Entry] a PR row
      # @param from [String]
      # @param ref_width [Integer] the ref column's width, over the rows shown
      # @param focused [Boolean] whether it is the focused row
      # @return [Array<String>] one line
      sig { params(entry: Board::Entry, from: String, ref_width: Integer, focused: T::Boolean).returns(T::Array[String]) }
      def pull_request_lines(entry, from, ref_width, focused:)
        pull_request = T.must(entry.pull_request)
        lead = "#{focused ? FOCUSED : UNFOCUSED}#{INDENT * entry.depth}#{LEAF}"
        cell = @state_column.standing_cell(pull_request.standing)
        ["#{lead}#{cell} #{pull_request.ref.relative_to(from).ljust(ref_width)}  #{pull_request.caption}"]
      end

      # @param row [BoardState::Row]
      # @param expanded [Boolean]
      # @return [String] ▾ for an expanded sub-plan, ▸ for a collapsed one, blank for a leaf
      sig { params(row: BoardState::Row, expanded: T::Boolean).returns(String) }
      def fold_mark(row, expanded:)
        return LEAF unless row.sub_plan

        expanded ? EXPANDED : COLLAPSED
      end

      # @param state [BoardState]
      # @param row [BoardState::Row] a sub-plan's
      # @return [String] `N of M`
      sig { params(state: BoardState, row: BoardState::Row).returns(String) }
      def progress(state, row)
        done, total = state.progress(row.ref)
        "#{done} of #{total}"
      end

      # @param state [BoardState]
      # @param status [BuildRecord::Status]
      # @param from [String]
      # @return [String] the tally once written; else where the driver is — dead, held, paused, or driving
      sig { params(state: BoardState, status: BuildRecord::Status, from: String).returns(String) }
      def footer(state, status, from)
        tally = state.tally
        return tally_line(tally, from) if tally
        return ABANDONED if status == BuildRecord::Status::Abandoned

        waiting = state.waiting
        return "waiting until #{waiting.fetch("until")} — #{waiting.fetch("reason")}" if waiting

        state.paused? ? PAUSED : DRIVING
      end

      # The tally as the log prints it, the kept worktrees aside; the
      # error it ended on, when one, closes it.
      #
      # @param tally [Hash] the tally event
      # @param from [String]
      # @return [String]
      sig { params(tally: T::Hash[String, T.untyped], from: String).returns(String) }
      def tally_line(tally, from)
        parts = BuildEvent::Tally::REF_KEYS.filter_map do |key|
          refs = T.cast(tally.fetch(key, []), T::Array[String])
          "#{key.tr("_", " ")}: #{refs.map { |ref| IssueRef.parse(ref, default_repo: "").relative_to(from) }.join(", ")}" unless refs.empty?
        end
        error = tally[BuildEvent::Tally::ERROR_KEY]
        ended = error ? " — #{BuildEvent::Tally::ERROR_KEY}: #{error}" : ""
        "#{parts.empty? ? BuildEvent::Tally::NOTHING : "#{BuildEvent::Tally::TALLY_PREFIX}#{parts.join(" · ")}"}#{ended}"
      end
    end
  end
end
