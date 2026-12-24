# typed: strict
# frozen_string_literal: true

require_relative "display_width"
require_relative "state"

module Dev
  module Plan
    # The state column of a node's terminal line — `<glyph> <state>`,
    # padded to one width — shared by `dev plan graph`'s renderer and
    # `dev plan build`'s `state` lines so a node reads the same on both
    # (dev#1146). The padding is by display width (`DisplayWidth`), not
    # character count, so the ref column after it starts at one offset
    # whatever the glyph; the gap after the glyph is `DisplayWidth`'s, two
    # spaces after one the font draws over the cell after it.
    class StateColumn
      extend T::Sig

      sig { void }
      def initialize
        # The widest cell over the whole enum, so the column never has to
        # be retuned when a state's word or glyph changes.
        @width = T.let(State.values.map { |state| DisplayWidth.cells(text(state)) }.max || 0, Integer)
      end

      # @return [Integer] the column's width, in terminal cells
      sig { returns(Integer) }
      attr_reader :width

      # @param state [State]
      # @return [String] `<glyph><gap><state>`, padded with spaces to the column's width
      sig { params(state: State).returns(String) }
      def cell(state)
        unpadded = text(state)
        unpadded + (" " * (@width - DisplayWidth.cells(unpadded)))
      end

      private

      # @param state [State]
      # @return [String] the cell before padding
      sig { params(state: State).returns(String) }
      def text(state)
        "#{state.glyph}#{DisplayWidth.gap(state.glyph)}#{state.serialize}"
      end
    end
  end
end
