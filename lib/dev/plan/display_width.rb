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
    # A symbol the selector makes an emoji of is drawn two cells wide,
    # but how far the terminal advances over it is the terminal's choice:
    # one cell in some, two in others. The measure assumes two until
    # `calibrate` is told otherwise from the terminal's own answer
    # (GlyphProbe). Under an advance of one, such a glyph draws over the
    # cell after it, and `gap` answers two spaces so one blank cell still
    # shows before what follows.
    module DisplayWidth
      extend T::Sig

      # Characters that draw nothing: the emoji variation selectors and the
      # zero-width joiner.
      ZERO_WIDTH = T.let(["\u{FE0E}", "\u{FE0F}", "\u{200D}"].freeze, T::Array[String])
      # A code point the terminal advances two cells for: one with emoji
      # presentation by default (⏳, ❌, 🟢 …).
      EMOJI_PRESENTATION = /\A\p{Emoji_Presentation}\z/
      # The selector that asks for emoji presentation of a code point that
      # has none by default (⏸, 🛠, ⚠).
      EMOJI_SELECTOR = "\u{FE0F}"
      # How many cells every font draws a selector glyph over.
      SELECTOR_DRAWN = 2
      # The advance assumed for a selector glyph until the terminal says.
      DEFAULT_SELECTOR_ADVANCE = 2
      # What ends a string cut to fit: one cell.
      ELLIPSIS = "…"

      @selector_advance = T.let(DEFAULT_SELECTOR_ADVANCE, Integer)

      class << self
        extend T::Sig

        # @return [Integer] the cells a selector glyph advances: one or two
        sig { returns(Integer) }
        attr_reader :selector_advance

        # Set the advance of a selector glyph from the terminal's answer.
        #
        # @param advance [Integer] one or two
        # @return [void]
        # @raise [ArgumentError] anything else
        sig { params(advance: Integer).void }
        def calibrate(advance)
          raise ArgumentError, "a selector glyph advances one cell or two, not #{advance}" unless [1, SELECTOR_DRAWN].include?(advance)

          @selector_advance = advance
        end

        # @param string [String]
        # @return [Integer] two per emoji, none for a selector or joiner, one for anything else
        sig { params(string: String).returns(Integer) }
        def cells(string)
          widths(string).sum
        end

        # The spaces to set after a glyph so that one blank cell shows
        # before what follows: one, plus one for each cell the glyph draws
        # beyond what it advances.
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
          characters = string.chars
          characters.each_with_index.map do |character, index|
            if ZERO_WIDTH.include?(character) then 0
            elsif character.match?(EMOJI_PRESENTATION) then 2
            elsif selector_glyph?(characters, index) then @selector_advance
            else 1
            end
          end
        end

        # @param characters [Array<String>]
        # @param index [Integer]
        # @return [Boolean] whether the character at index is made an emoji by the selector after it
        sig { params(characters: T::Array[String], index: Integer).returns(T::Boolean) }
        def selector_glyph?(characters, index)
          characters[index + 1] == EMOJI_SELECTOR && !T.must(characters[index]).match?(EMOJI_PRESENTATION)
        end

        # @param string [String]
        # @return [Integer] the cells the string's glyphs draw beyond what
        #   they advance: per selector glyph, what it draws less what it advances
        sig { params(string: String).returns(Integer) }
        def overdraw(string)
          characters = string.chars
          selector_glyphs = characters.each_index.count { |index| selector_glyph?(characters, index) }
          selector_glyphs * (SELECTOR_DRAWN - @selector_advance)
        end
      end
    end
  end
end
