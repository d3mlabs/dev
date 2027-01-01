# typed: strict
# frozen_string_literal: true

require_relative "display_width"
require_relative "frame"
require_relative "pull_request"
require_relative "state"
require_relative "state_column"
require_relative "terminal_row"

module Dev
  module Plan
    # A frame as lines (dev#1155; plans#135): a pure function of the
    # `Frame` the presenter computed — one line per cell row, exactly
    # the frame's height, each cut to its width. The first line is the
    # title, the last the keys, the one above it the footer; the body
    # between is the screen's: the board's notes and the rows of its
    # page in `graph`'s columns — the focus mark, the tree indent, the
    # fold mark, the state cell, the driver cell, the ref, the caption —
    # each subline at the title column, each line cut at the edge, never
    # wrapped, since a wrapped row would push the ones below off the
    # screen, and a row the board's driver does not drive drawn dim
    # (plans#139, *the driver is a column, not a state*); a node's
    # details as facts wrapped under their label and findings wrapped
    # under their glyph; a pass's log as the last lines that fit. The
    # words are the presenter's; this is where they go.
    class BoardRenderer
      extend T::Sig

      # One line of a screen's body before it is cut to width, and
      # whether it is drawn dim: the dim is put on after the cut, so its
      # escape codes never count as cells.
      class Line < T::Struct
        const :text, String
        const :dimmed, T::Boolean, default: false
      end

      FOCUSED = "❯ "
      UNFOCUSED = "  "
      EXPANDED = "▾ "
      COLLAPSED = "▸ "
      LEAF = "  "
      # What each level of the tree is set in by.
      INDENT = "  "
      # How a dimmed line is drawn: faint on, then normal intensity back at its end.
      DIM = "\e[2m"
      DIM_OFF = "\e[22m"
      # Where a pass's log is shown before the pass wrote anything.
      NO_LOG = "(no output yet)"
      # The details screen's label column: each fact's name, padded to it.
      DETAILS_LABEL_WIDTH = 11
      # The column a details finding's continuation starts at: under its message, past the glyph.
      FINDING_INDENT = T.let(UNFOCUSED.size + 2, Integer)

      # @param state_column [StateColumn] the state cell, `graph`'s
      sig { params(state_column: StateColumn).void }
      def initialize(state_column: StateColumn.new)
        @state_column = state_column
      end

      # @param frame [Frame]
      # @return [Array<String>] exactly `frame.height` lines, each at most `frame.width` cells
      sig { params(frame: Frame).returns(T::Array[String]) }
      def lines(frame)
        screen = frame.screen
        body = case screen
        when Frame::Screen::Board then board_body(frame)
        when Frame::Screen::Details then details_body(frame).map { |text| Line.new(text: text) }
        when Frame::Screen::Log then log_body(frame).map { |text| Line.new(text: text) }
        else T.absurd(screen)
        end
        fitted(frame, body)
      end

      private

      # The lines of a screen: title, body padded to the body's height, footer, keys — each cut to width, the dim ones drawn so.
      #
      # @param frame [Frame]
      # @param body [Array<Line>] the screen's lines under the title
      # @return [Array<String>]
      sig { params(frame: Frame, body: T::Array[Line]).returns(T::Array[String]) }
      def fitted(frame, body)
        shown = body.take(frame.body_height)
        shown += Array.new(frame.body_height - shown.size) { Line.new(text: "") }
        chrome = [Line.new(text: frame.title), *shown, Line.new(text: frame.footer), Line.new(text: frame.keys)]
        chrome.take([frame.height, 1].max).map { |line| drawn(line, frame.width) }
      end

      # @param line [Line]
      # @param width [Integer] the cells the line has
      # @return [String] the text cut to the width, wrapped in the dim codes when the line is dimmed
      sig { params(line: Line, width: Integer).returns(String) }
      def drawn(line, width)
        text = DisplayWidth.fit(line.text, width)
        line.dimmed ? "#{DIM}#{text}#{DIM_OFF}" : text
      end

      # The board: the notes under the title, set in from the edge as
      # the rows are, then the page's rows, the driver and ref columns
      # each as wide as the widest among every row shown, on the page or
      # off it.
      #
      # @param frame [Frame]
      # @return [Array<Line>]
      sig { params(frame: Frame).returns(T::Array[Line]) }
      def board_body(frame)
        driver_width = frame.rows.map { |row| row.driver.size }.max || 0
        ref_width = frame.rows.map { |row| row.ref.size }.max || 0
        notes = frame.notes.map { |note| Line.new(text: "#{UNFOCUSED}#{note}") }
        notes + frame.page.flat_map { |row| row_lines(row, driver_width, ref_width) }
      end

      # One row's lines: the focus mark, the tree indent, the fold mark,
      # then `graph`'s columns — the state cell, the driver cell, the
      # ref, the caption; each subline at the title column; every line
      # dim when the row is.
      #
      # @param row [Frame::Row]
      # @param driver_width [Integer] the driver column's width
      # @param ref_width [Integer] the ref column's width
      # @return [Array<Line>] as many as `row.height`
      sig { params(row: Frame::Row, driver_width: Integer, ref_width: Integer).returns(T::Array[Line]) }
      def row_lines(row, driver_width, ref_width)
        lead = "#{row.focused ? FOCUSED : UNFOCUSED}#{INDENT * row.depth}#{fold_mark(row.fold)}"
        title_column = " " * (lead.size + @state_column.width + 1 + driver_width + 2 + ref_width + 2)
        first = "#{lead}#{cell(row.mark)} #{row.driver.ljust(driver_width)}  #{row.ref.ljust(ref_width)}  #{row.caption}"
        [first, *row.sublines.map { |subline| "#{title_column}#{subline}" }].map { |text| Line.new(text: text, dimmed: row.dimmed) }
      end

      # @param mark [State, PullRequest::Standing] a node's state, or the PR row's standing
      # @return [String] the state column's cell for it
      sig { params(mark: T.any(State, PullRequest::Standing)).returns(String) }
      def cell(mark)
        case mark
        when State then @state_column.cell(mark)
        when PullRequest::Standing then @state_column.standing_cell(mark)
        else T.absurd(mark)
        end
      end

      # @param fold [Frame::Fold]
      # @return [String] ▾ for an expanded plan, ▸ for a collapsed one, blank for a leaf
      sig { params(fold: Frame::Fold).returns(String) }
      def fold_mark(fold)
        case fold
        when Frame::Fold::Leaf then LEAF
        when Frame::Fold::Expanded then EXPANDED
        when Frame::Fold::Collapsed then COLLAPSED
        else T.absurd(fold)
        end
      end

      # A node's details: each fact wrapped under its label, then each
      # finding wrapped under its message.
      #
      # @param frame [Frame]
      # @return [Array<String>]
      sig { params(frame: Frame).returns(T::Array[String]) }
      def details_body(frame)
        frame.facts.flat_map { |fact| wrapped(labelled(fact.label) + fact.text, frame.width) } +
          frame.findings.flat_map { |finding| wrapped("#{UNFOCUSED}#{finding}", frame.width, indent: FINDING_INDENT) }
      end

      # @param label [String] a fact's name; blank for a line that continues the fact above
      # @return [String] the label column: `name:` padded to its width, or the width blank
      sig { params(label: String).returns(String) }
      def labelled(label)
        (label.empty? ? "" : "#{label}:").ljust(DETAILS_LABEL_WIDTH)
      end

      # @param text [String] a details line
      # @param width [Integer]
      # @param indent [Integer] the column a continuation starts at
      # @return [Array<String>] the line wrapped between words to the width
      sig { params(text: String, width: Integer, indent: Integer).returns(T::Array[String]) }
      def wrapped(text, width, indent: DETAILS_LABEL_WIDTH)
        TerminalRow.new(text: text, indent: indent).lines(width)
      end

      # A pass's log: its last lines that fit, following as it grows; a
      # line a pass rewrote with carriage returns shows as it last stood.
      #
      # @param frame [Frame]
      # @return [Array<String>]
      sig { params(frame: Frame).returns(T::Array[String]) }
      def log_body(frame)
        shown = frame.text.empty? ? [NO_LOG] : frame.text.lines(chomp: true).map { |line| line.split("\r").last || "" }
        shown.last(frame.body_height)
      end
    end
  end
end
