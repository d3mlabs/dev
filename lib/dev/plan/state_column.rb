# typed: strict
# frozen_string_literal: true

require_relative "state"

module Dev
  module Plan
    # The state column of a node's terminal line — `<glyph> <state>`,
    # padded to one width — shared by `dev plan graph`'s renderer and
    # `dev plan build`'s `state` lines so a node reads the same on both
    # (dev#1146). The padding is by display width, not character count:
    # a glyph is two terminal cells, and the variation selector some carry
    # (⏸️, 🛠️, ⚠️) is a character of its own that draws nothing, so
    # `ljust` would leave those lines one cell short.
    class StateColumn
      extend T::Sig

      # Characters that draw nothing: the emoji variation selectors and the
      # zero-width joiner.
      ZERO_WIDTH = T.let(["\u{FE0E}", "\u{FE0F}", "\u{200D}"].freeze, T::Array[String])
      # A code point a terminal draws two cells wide: one with emoji
      # presentation by default (⏳, ❌, 🟢 …), or one made an emoji by the
      # selector after it (⏸ + U+FE0F).
      EMOJI_PRESENTATION = /\A\p{Emoji_Presentation}\z/
      EMOJI_SELECTOR = "\u{FE0F}"

      sig { void }
      def initialize
        # The widest cell over the whole enum, so the column never has to
        # be retuned when a state's word or glyph changes.
        @width = T.let(State.values.map { |state| display_width(text(state)) }.max || 0, Integer)
      end

      # @return [Integer] the column's width, in terminal cells
      sig { returns(Integer) }
      attr_reader :width

      # @param state [State]
      # @return [String] `<glyph> <state>`, padded with spaces to the column's width
      sig { params(state: State).returns(String) }
      def cell(state)
        unpadded = text(state)
        unpadded + (" " * (@width - display_width(unpadded)))
      end

      # How many terminal cells a string occupies: two per emoji, none for
      # a selector or joiner, one for anything else.
      #
      # @param string [String]
      # @return [Integer]
      sig { params(string: String).returns(Integer) }
      def display_width(string)
        characters = string.chars
        characters.each_with_index.sum do |character, index|
          if ZERO_WIDTH.include?(character) then 0
          elsif character.match?(EMOJI_PRESENTATION) || characters[index + 1] == EMOJI_SELECTOR then 2
          else 1
          end
        end
      end

      private

      # @param state [State]
      # @return [String] the cell before padding
      sig { params(state: State).returns(String) }
      def text(state)
        "#{state.glyph} #{state.serialize}"
      end
    end
  end
end
