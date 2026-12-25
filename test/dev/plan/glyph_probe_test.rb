# typed: false
# frozen_string_literal: true

require "test_helper"
require "stringio"
require "dev/plan/glyph_probe"

# The terminal's own answer to how far a selector glyph advances: the
# glyph written at the line's start, the cursor position asked for, the
# column read back, the line cleared.
transform!(RSpock::AST::Transformation)
class Dev::Plan::GlyphProbeTest < Minitest::Test
  test "the terminal answering column #{column} after the glyph means it advanced #{advance.inspect} cells" do
    Given "a terminal whose reply is already on the input"
    reader, writer = IO.pipe
    writer.write(reply)
    writer.close
    output = StringIO.new
    probe = Dev::Plan::GlyphProbe.new(input: reader, output: output, timeout: 0.05)

    When
    measured = probe.advance("⏸️")

    Then "the glyph was written at the line's start with the position request, and the line was cleared after"
    [measured] == [advance]
    output.string == "\r⏸️\e[6n\r\e[K"

    Cleanup
    reader.close

    Where
    reply         | column | advance
    "\e[12;3R"    | 3      | 2
    "\e[12;2R"    | 2      | 1
    "\e[3R"       | nil    | nil
    "garbage"     | nil    | nil
    ""            | nil    | nil
  end

  test "a terminal that does not answer within the timeout leaves the measure unknown and the line cleared" do
    Given "an input nothing writes to"
    reader, writer = IO.pipe
    output = StringIO.new
    probe = Dev::Plan::GlyphProbe.new(input: reader, output: output, timeout: 0.05)

    When
    measured = probe.advance("⏸️")

    Then
    measured.nil?
    output.string == "\r⏸️\e[6n\r\e[K"

    Cleanup
    writer.close
    reader.close
  end
end
