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

      class << self
        extend T::Sig

        # @param string [String]
        # @return [Integer] two per emoji, none for a selector or joiner, one for anything else
        sig { params(string: String).returns(Integer) }
        def cells(string)
          characters = string.chars
          characters.each_with_index.sum do |character, index|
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
