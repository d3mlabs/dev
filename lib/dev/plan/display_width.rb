# typed: strict
# frozen_string_literal: true

module Dev
  module Plan
    # How many terminal cells a string occupies — what the terminal view
    # measures by, never character count (dev#1146): the cells the
    # terminal advances over the string. An emoji is two cells; the
    # variation selector some carry (⏸️, 🛠️, ⚠️) is a character of its
    # own that advances none, so `size` and `ljust` would leave a line a
    # cell short. The state column pads by it and a row wraps by it
    # (dev#1152).
    #
    # The terminal advances by a code point's own width and ignores the
    # selector: ⏸ + U+FE0F advances one cell, as ⏸ alone does, while the
    # font draws the emoji two cells wide — over the cell after it. A
    # glyph that draws wider than it advances is followed by a gap of
    # two spaces (`gap`), so one blank cell shows before what follows.
    module DisplayWidth
      extend T::Sig

      # Characters that draw nothing: the emoji variation selectors and the
      # zero-width joiner.
      ZERO_WIDTH = T.let(["\u{FE0E}", "\u{FE0F}", "\u{200D}"].freeze, T::Array[String])
      # A code point the terminal advances two cells for: one with emoji
      # presentation by default (⏳, ❌, 🟢 …).
      EMOJI_PRESENTATION = /\A\p{Emoji_Presentation}\z/
      # The selector that asks for emoji presentation of a code point that
      # has none by default (⏸, 🛠, ⚠): the font draws two cells, the
      # terminal advances one.
      EMOJI_SELECTOR = "\u{FE0F}"
      # What ends a string cut to fit: one cell.
      ELLIPSIS = "…"

      class << self
        extend T::Sig

        # @param string [String]
        # @return [Integer] two per emoji, none for a selector or joiner, one for anything else
        sig { params(string: String).returns(Integer) }
        def cells(string)
          widths(string).sum
        end

        # The spaces to set after a glyph so that one blank cell shows
        # before what follows: two after a glyph the font draws over the
        # cell after it, one otherwise.
        #
        # @param glyph [String]
        # @return [String]
        sig { params(glyph: String).returns(String) }
        def gap(glyph)
          " " * (1 + overdraw(glyph))
        end

        # The string cut to at most `width` cells, ending in the ellipsis
        # when anything was cut — how a board row meets the screen's edge
        # (dev#1155), where a wrap would push the rows below off it.
        #
        # @param string [String]
        # @param width [Integer] the cells available
        # @return [String]
        sig { params(string: String, width: Integer).returns(String) }
        def fit(string, width)
          characters = string.chars
          per_character = widths(string)
          return string if per_character.sum <= width
          return "" if width < 1

          kept = +""
          used = 0
          characters.each_with_index do |character, index|
            break if used + per_character.fetch(index) > width - 1

            kept << character
            used += per_character.fetch(index)
          end
          "#{kept}#{ELLIPSIS}"
        end

        private

        # @param string [String]
        # @return [Array<Integer>] the cells the terminal advances for each character, in order
        sig { params(string: String).returns(T::Array[Integer]) }
        def widths(string)
          string.chars.map do |character|
            if ZERO_WIDTH.include?(character) then 0
            elsif character.match?(EMOJI_PRESENTATION) then 2
            else 1
            end
          end
        end

        # @param string [String]
        # @return [Integer] the cells the string's glyphs draw beyond what
        #   they advance: one per code point the selector makes an emoji of
        sig { params(string: String).returns(Integer) }
        def overdraw(string)
          characters = string.chars
          characters.each_with_index.count do |character, index|
            characters[index + 1] == EMOJI_SELECTOR && !character.match?(EMOJI_PRESENTATION)
          end
        end
      end
    end
  end
end
