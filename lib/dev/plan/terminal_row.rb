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
    class TerminalRow
      extend T::Sig

      # A word with the spaces before it, so a break keeps the columns'
      # spacing on the line it stays on and drops it on the line it opens.
      WORD = / *\S+/

      # @return [String] the row, Ui markup included
      sig { returns(String) }
      attr_reader :text

      # @return [Integer] the cell a continuation line starts at
      sig { returns(Integer) }
      attr_reader :indent

      # @param text [String] the row, Ui markup included
      # @param indent [Integer] the cell a continuation line starts at: the row's title column
      sig { params(text: String, indent: Integer).void }
      def initialize(text:, indent:)
        @text = text
        @indent = indent
      end

      # The row as the lines it takes on a terminal of `width` cells.
      #
      # @param width [Integer, nil] the cells a line has; nil is no edge, the row whole
      # @return [Array<String>] the row's lines, the first one whole and each continuation indented
      sig { params(width: T.nilable(Integer)).returns(T::Array[String]) }
      def lines(width)
        return [@text] if width.nil?

        # A title column beyond the edge (a very narrow terminal) would
        # leave no room for any word: such a row hangs at the margin.
        hang = @indent < width ? @indent : 0
        lines = T.let([], T::Array[String])
        current = +""
        used = 0
        @text.scan(WORD) do |word|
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

      private

      # @param word [String]
      # @return [String] the word as the terminal shows it, a glyph's markup resolved
      sig { params(word: String).returns(String) }
      def plain(word)
        CLI::UI.fmt(word, enable_color: false)
      end
    end
  end
end
