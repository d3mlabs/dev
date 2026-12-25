# typed: strict
# frozen_string_literal: true

require "io/console"
require "stringio"

module Dev
  module Plan
    # The terminal's own answer to how many cells a glyph advances — what
    # no table can settle for a symbol made an emoji by a variation
    # selector (⏸️, 🛠️, ⚠️): one terminal advances a cell for it, another
    # two, and each draws what follows accordingly. The glyph is written at
    # the start of the line, the terminal is asked which column it is now
    # at (the position report, CSI 6n), the column read back is the advance,
    # and the line is cleared. A terminal that does not answer in time
    # leaves the measure unknown.
    class GlyphProbe
      extend T::Sig

      # Ask the terminal which row and column it is at.
      POSITION_REQUEST = "\e[6n"
      # Its answer: ESC [ <row> ; <column> R.
      POSITION_REPORT = /\e\[(?<row>\d+);(?<column>\d+)R/
      # Back to the line's start, and the line cleared.
      LINE_START = "\r"
      CLEAR_LINE = "\r\e[K"
      # How long a terminal gets to answer: a local one answers in
      # microseconds, a remote one within a round trip.
      DEFAULT_TIMEOUT = 0.25
      # How much an answer is at most.
      REPORT_BYTES = 32

      # @param input [IO] the terminal's input, where the report arrives
      # @param output [IO] the terminal's output, where the glyph is written
      # @param timeout [Float] seconds to wait for the report
      sig { params(input: IO, output: T.any(IO, StringIO), timeout: Float).void }
      def initialize(input:, output:, timeout: DEFAULT_TIMEOUT)
        @input = input
        @output = output
        @timeout = timeout
      end

      # @param glyph [String] the glyph to measure
      # @return [Integer, nil] the cells the terminal advanced over it; nil when it did not say
      sig { params(glyph: String).returns(T.nilable(Integer)) }
      def advance(glyph)
        @output.write("#{LINE_START}#{glyph}#{POSITION_REQUEST}")
        @output.flush
        report = raw { read_report }
        @output.write(CLEAR_LINE)
        @output.flush
        match = report&.match(POSITION_REPORT)
        match && Integer(T.must(match[:column])) - 1
      end

      private

      # The block with the terminal's input in raw mode, so the report is
      # read byte by byte and never echoed; as it is when the input is not
      # a terminal.
      sig { params(block: T.proc.returns(T.nilable(String))).returns(T.nilable(String)) }
      def raw(&block)
        @input.tty? ? T.unsafe(@input).raw(intr: true, &block) : yield
      end

      # @return [String, nil] what arrived within the timeout, up to the report's end
      sig { returns(T.nilable(String)) }
      def read_report
        ready, = IO.select([@input], nil, nil, @timeout)
        return nil if ready.nil?

        @input.read_nonblock(REPORT_BYTES)
      rescue IO::WaitReadable, EOFError
        nil
      end
    end
  end
end
