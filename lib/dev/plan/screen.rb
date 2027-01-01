# typed: strict
# frozen_string_literal: true

require "io/console"
require_relative "key"

module Dev
  module Plan
    # The terminal the board draws on (dev#1155) — the one place the
    # board touches the console: the alternate screen, raw mode, the
    # caret hidden, `SIGWINCH` noted, the keys read as they arrive and
    # answered one at a time, one frame written in place, and a URL
    # opened in the browser. Over
    # `io/console`, no curses. Raw mode keeps `ISIG`, so Ctrl-C is still
    # the driver's interrupt, and everything opened is restored on every
    # way out of {#open}. Writes go to the output as handed — the
    # process's own stdout, not the Ui's wrapped one, so no frame bar is
    # drawn into the board.
    class Screen
      extend T::Sig

      ALTERNATE_ON = "\e[?1049h"
      ALTERNATE_OFF = "\e[?1049l"
      CURSOR_HIDE = "\e[?25l"
      CURSOR_SHOW = "\e[?25h"
      HOME = "\e[H"
      CLEAR_TO_END_OF_LINE = "\e[K"
      CLEAR_BELOW = "\e[J"
      # The signal a terminal sends on resize.
      RESIZE_SIGNAL = "WINCH"
      # How much one read takes off the input: every press since the last
      # read — a wheel notch's three arrows, a held arrow's repeats — so a
      # burst is never cut in the middle of a sequence.
      READ_BYTES = 4096
      # What `size` answers when the terminal will not say.
      DEFAULT_SIZE = T.let([24, 80].freeze, [Integer, Integer])
      # What opens a URL in the browser, by OS (`Platform.os`); the
      # freedesktop opener anywhere else.
      OPENERS = T.let({ "darwin" => "open", "linux" => "xdg-open" }.freeze, T::Hash[String, String])
      DEFAULT_OPENER = "xdg-open"

      class << self
        extend T::Sig

        # The screen, when both ends are a terminal; nothing on a pipe, a
        # file, or a job.
        #
        # @param input [IO] where keys come from
        # @param output [IO] where frames go
        # @param host_os [String] `Platform.os`, for the browser opener
        # @return [Screen, nil]
        sig { params(input: IO, output: IO, host_os: String).returns(T.nilable(Screen)) }
        def attached(input:, output:, host_os:)
          input.tty? && output.tty? ? new(input: input, output: output, opener: OPENERS.fetch(host_os, DEFAULT_OPENER)) : nil
        end
      end

      # @param input [IO] the terminal's input
      # @param output [IO] the terminal's output
      # @param opener [String] the command that opens a URL in the browser
      sig { params(input: IO, output: IO, opener: String).void }
      def initialize(input:, output:, opener:)
        @input = input
        @output = output
        @opener = opener
        # The self-pipe a resize writes to, so a key read waiting on the
        # input returns at once and the caller redraws at the new size.
        resize_reader, resize_writer = IO.pipe
        @resize_reader = T.let(resize_reader, IO)
        @resize_writer = T.let(resize_writer, IO)
        # The keys of the last read not yet answered: one read holds every
        # press since the one before it, and {#read_key} answers one per call.
        @pending = T.let([], T::Array[Key])
      end

      # The alternate screen in raw mode, the caret hidden, the resize
      # signal noted, for the block; all undone after it, however it ends.
      #
      # @yieldreturn the block's value, answered
      sig { type_parameters(:T).params(block: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
      def open(&block)
        previous = Signal.trap(RESIZE_SIGNAL) { @resize_writer.write_nonblock("r", exception: false) }
        @output.write(ALTERNATE_ON + CURSOR_HIDE)
        @output.flush
        T.unsafe(@input).raw(intr: true) { block.call }
      ensure
        @output.write(CURSOR_SHOW + ALTERNATE_OFF)
        @output.flush
        Signal.trap(RESIZE_SIGNAL, previous || "DEFAULT")
      end

      # @return [Array(Integer, Integer)] rows, columns
      sig { returns([Integer, Integer]) }
      def size
        rows, columns = T.unsafe(@output).winsize
        rows.to_i.positive? && columns.to_i.positive? ? [rows.to_i, columns.to_i] : DEFAULT_SIZE
      end

      # One key: the next of the last read's, at once, while it left any;
      # else one read, waiting at most `timeout` seconds for it — or
      # less, when the terminal is resized meanwhile: the caller redraws
      # either way. What the resize signal wrote to the self-pipe is read
      # off it, so the next wait is a wait again.
      #
      # @param timeout [Float] seconds
      # @return [Key, nil] the key pressed; nil with none, one the board has
      #   no use for, a resize, or an input at its end
      sig { params(timeout: Float).returns(T.nilable(Key)) }
      def read_key(timeout)
        return @pending.shift unless @pending.empty?

        ready, = IO.select([@input, @resize_reader], nil, nil, timeout)
        return nil if ready.nil?

        @resize_reader.read_nonblock(READ_BYTES) if ready.include?(@resize_reader)
        return nil unless ready.include?(@input)

        @pending = Key.scan(@input.read_nonblock(READ_BYTES))
        @pending.shift
      rescue IO::WaitReadable, EOFError
        nil
      end

      # One frame, drawn over the last from the top-left, each line
      # cleared to its end and whatever was below the last cleared too.
      #
      # @param lines [Array<String>]
      # @return [void]
      sig { params(lines: T::Array[String]).void }
      def draw(lines)
        @output.write(HOME + lines.map { |line| "#{line}#{CLEAR_TO_END_OF_LINE}" }.join("\r\n") + CLEAR_BELOW)
        @output.flush
      end

      # @param url [String] a page
      # @return [void]
      sig { params(url: String).void }
      def open_in_browser(url)
        Kernel.system(@opener, url)
      end
    end
  end
end
