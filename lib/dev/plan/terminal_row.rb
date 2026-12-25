# typed: strict
# frozen_string_literal: true

require "cli/ui"
require_relative "display_width"

module Dev
  module Plan
    # One row of the terminal view — a node's line in `graph`, an event's
    # line in `build` — and the column its continuations hang under when
    # the row is wider than the terminal (dev#1152): the glyph and the
    # ref stand alone on the first line, and the rest wraps indented to
    # the title column, so a wrapped row still reads as one. A row breaks
    # between words only: a link (one word) that does not fit moves whole
    # to the next line, never cut. Widths are display widths, markup
    # resolved, as the state column's are.
    #
    # A row may carry sublines — a node's reason: what blocks it, what
    # holds it. Each is a line of its own under the row, at the title
    # column and opening with ↳, so a long title never pushes it off the
    # edge; it wraps under its own words, the ↳ once.
    #
    # A row may carry rows under it — a built node's PR line (dev#1180):
    # each a row of its own, printed after the sublines and wrapped under
    # its own title column.
    class TerminalRow
      extend T::Sig

      # A word with the spaces before it, so a break keeps the columns'
      # spacing on the line it stays on and drops it on the line it opens.
      WORD = / *\S+/
      # What opens a subline, followed by a space.
      SUBLINE_MARK = "↳ "

      # @return [String] the row, Ui markup included
      sig { returns(String) }
      attr_reader :text

      # @return [Integer] the cell a continuation line starts at
      sig { returns(Integer) }
      attr_reader :indent

      # @return [Array<String>] the lines under the row, without their mark
      sig { returns(T::Array[String]) }
      attr_reader :sublines

      # @return [Array<TerminalRow>] the rows under this one, after its sublines
      sig { returns(T::Array[TerminalRow]) }
      attr_reader :under

      # @param text [String] the row, Ui markup included
      # @param indent [Integer] the cell a continuation line starts at: the row's title column
      # @param sublines [Array<String>] the lines under the row, each set at the title column behind ↳
      # @param under [Array<TerminalRow>] the rows under this one, after its sublines
      sig { params(text: String, indent: Integer, sublines: T::Array[String], under: T::Array[TerminalRow]).void }
      def initialize(text:, indent:, sublines: [], under: [])
        @text = text
        @indent = indent
        @sublines = sublines
        @under = under
      end

      # The row as the lines it takes on a terminal of `width` cells: the
      # row's own, each subline's, then each row under it.
      #
      # @param width [Integer, nil] the cells a line has; nil is no edge, every line whole
      # @return [Array<String>] the row's lines, the first one whole and each continuation indented
      sig { params(width: T.nilable(Integer)).returns(T::Array[String]) }
      def lines(width)
        own = wrap(@text, @indent, width)
        sublines = @sublines.flat_map do |subline|
          wrap("#{" " * @indent}#{SUBLINE_MARK}#{subline}", @indent + SUBLINE_MARK.size, width)
        end
        own + sublines + @under.flat_map { |row| row.lines(width) }
      end

      private

      # @param text [String] a line, Ui markup included
      # @param indent [Integer] the cell its continuations start at
      # @param width [Integer, nil] the cells a line has; nil is no edge
      # @return [Array<String>]
      sig { params(text: String, indent: Integer, width: T.nilable(Integer)).returns(T::Array[String]) }
      def wrap(text, indent, width)
        return [text] if width.nil?

        # A title column beyond the edge (a very narrow terminal) would
        # leave no room for any word: such a row hangs at the margin.
        hang = indent < width ? indent : 0
        lines = T.let([], T::Array[String])
        current = +""
        used = 0
        text.scan(WORD) do |word|
          cells = DisplayWidth.cells(plain(T.cast(word, String)))
          if current.empty? || used + cells <= width
            current << word
            used += cells
          else
            lines << current
            opening = T.cast(word, String).lstrip
            current = (" " * hang) + opening
            used = hang + DisplayWidth.cells(plain(opening))
          end
        end
        lines << current
      end

      # @param word [String]
      # @return [String] the word as the terminal shows it, a glyph's markup resolved
      sig { params(word: String).returns(String) }
      def plain(word)
        CLI::UI.fmt(word, enable_color: false)
      end
    end
  end
end
