# typed: strict
# frozen_string_literal: true

require_relative "board_renderer"
require_relative "board_view"
require_relative "frame"
require_relative "key"
require_relative "screen"

module Dev
  module Plan
    # The board on a terminal (plans#135): `BoardView` over `Screen` —
    # which keeps the alternate screen, raw mode, `SIGWINCH` and the
    # browser opener — and `BoardRenderer`, which lays a frame out as
    # lines. A frame shown is rendered and drawn at once; nothing of it
    # is kept.
    class TerminalBoardView < BoardView
      extend T::Sig

      # @param screen [Screen] the terminal
      # @param renderer [BoardRenderer] what lays a frame out as lines
      sig { params(screen: Screen, renderer: BoardRenderer).void }
      def initialize(screen:, renderer: BoardRenderer.new)
        super()
        @screen = screen
        @renderer = renderer
      end

      sig { override.type_parameters(:T).params(block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
      def showing(&block)
        @screen.open(&block)
      end

      sig { override.returns([Integer, Integer]) }
      def size
        @screen.size
      end

      sig { override.params(frame: Frame).void }
      def show(frame)
        @screen.draw(@renderer.lines(frame))
      end

      sig { override.params(timeout: Float).returns(T.nilable(Key)) }
      def key(timeout:)
        @screen.read_key(timeout)
      end

      sig { override.params(url: String).void }
      def open(url)
        @screen.open_in_browser(url)
      end
    end
  end
end
