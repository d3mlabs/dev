# typed: strict
# frozen_string_literal: true

module Dev
  module Plan
    # How many terminal cells a string occupies — what the terminal view
    # measures by, never character count (dev#1146): a glyph is two
    # cells, and the variation selector some carry (⏸️, 🛠️, ⚠️) is a
    # character of its own that draws nothing, so `size` and `ljust`
    # would leave a line with one a cell short. The state column pads by
    # it and a row wraps by it (dev#1152).
    module DisplayWidth
      extend T::Sig

      # Characters that draw nothing: the emoji variation selectors and the
      # zero-width joiner.
      ZERO_WIDTH = T.let(["\u{FE0E}", "\u{FE0F}", "\u{200D}"].freeze, T::Array[String])
      # A code point a terminal draws two cells wide: one with emoji
      # presentation by default (⏳, ❌, 🟢 …), or one made an emoji by the
      # selector after it (⏸ + U+FE0F).
      EMOJI_PRESENTATION = /\A\p{Emoji_Presentation}\z/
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
        # @return [Array<Integer>] the cells each character draws, in order
        sig { params(string: String).returns(T::Array[Integer]) }
        def widths(string)
          characters = string.chars
          characters.each_with_index.map do |character, index|
            if ZERO_WIDTH.include?(character) then 0
            elsif character.match?(EMOJI_PRESENTATION) || characters[index + 1] == EMOJI_SELECTOR then 2
            else 1
            end
          end
        end
      end
    end
  end
end
