# typed: strict
# frozen_string_literal: true

require_relative "frame"
require_relative "key"

module Dev
  module Plan
    # The port the board is seen through (plans#135, *MVP with a passive
    # view*): it shows the frame the presenter computed, answers one key,
    # opens a page, says how big it is, and brackets the sitting — and
    # holds nothing of the board: no focus, no fold, no scroll, no row,
    # no last frame. `TerminalBoardView` is the adapter over `Screen` and
    # `BoardRenderer`; a fake stands in for it in tests, recording the
    # frames shown and replaying scripted keys. The presenter holds the
    # port and never an adapter.
    class BoardView
      extend T::Sig
      extend T::Helpers

      abstract!

      # The view for the sitting: the terminal adapter takes the
      # alternate screen for the block and gives it back after, however
      # the block ends.
      #
      # @yieldreturn the block's value, answered
      sig { abstract.type_parameters(:T).params(block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
      def showing(&block); end

      # @return [Array(Integer, Integer)] rows, columns — what a frame is computed for
      sig { abstract.returns([Integer, Integer]) }
      def size; end

      # @param frame [Frame] the whole screen, as the presenter computed it
      # @return [void]
      sig { abstract.params(frame: Frame).void }
      def show(frame); end

      # @param timeout [Float] seconds to wait for a key
      # @return [Key, nil] the key pressed; nil with none within the timeout
      sig { abstract.params(timeout: Float).returns(T.nilable(Key)) }
      def key(timeout:); end

      # @param url [String] a page to open in the browser
      # @return [void]
      sig { abstract.params(url: String).void }
      def open(url); end
    end
  end
end
