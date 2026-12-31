# typed: strict
# frozen_string_literal: true

require_relative "display_width"
require_relative "pull_request"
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
    #
    # The PR row under a built node (dev#1180) opens with the same column
    # over the PR's standing — `🧩 patch`, `⏳ pending`, `💥 conflicting`,
    # `❌ red`, `✋ mergeable` — so its ref lines up under the node's.
    class StateColumn
      extend T::Sig

      sig { void }
      def initialize
        # The widest cell over both enums, so the column never has to be
        # retuned when a state's or a standing's word or glyph changes.
        cells = State.values.map { |state| text(state.glyph, state.serialize) } +
          PullRequest::Standing.values.map { |standing| text(standing.glyph, standing.serialize) }
        @width = T.let(cells.map { |cell| DisplayWidth.cells(cell) }.max || 0, Integer)
      end

      # @return [Integer] the column's width, in terminal cells
      sig { returns(Integer) }
      attr_reader :width

      # @param state [State]
      # @return [String] `<glyph><gap><state>`, padded with spaces to the column's width
      sig { params(state: State).returns(String) }
      def cell(state)
        pad(text(state.glyph, state.serialize))
      end

      # @param standing [PullRequest::Standing] an open PR's
      # @return [String] `<glyph><gap><standing>`, padded with spaces to the column's width
      sig { params(standing: PullRequest::Standing).returns(String) }
      def standing_cell(standing)
        pad(text(standing.glyph, standing.serialize))
      end

      private

      # @param glyph [String]
      # @param word [String]
      # @return [String] the cell before padding
      sig { params(glyph: String, word: String).returns(String) }
      def text(glyph, word)
        "#{glyph}#{DisplayWidth.gap(glyph)}#{word}"
      end

      # @param unpadded [String] a cell before padding
      # @return [String] the cell at the column's width
      sig { params(unpadded: String).returns(String) }
      def pad(unpadded)
        unpadded + (" " * (@width - DisplayWidth.cells(unpadded)))
      end
    end
  end
end
