# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# The terminal view's measure (dev#1146, dev#1152): cells, not characters.
transform!(RSpock::AST::Transformation)
class Dev::Plan::DisplayWidthTest < Minitest::Test
  test "display width: #{text.inspect} is #{cells} cells" do
    Expect
    Dev::Plan::DisplayWidth.cells(text) == cells

    Where
    text         | cells
    ""           | 0
    "abc"        | 3
    "⏳"         | 2
    "🟢"         | 2
    "⏸️"         | 2
    "🛠️"         | 2
    "\u{FE0F}"   | 0
    "\u{200D}"   | 0
    "✅ done"     | 7
    "⏸️ held x"  | 9
  end

  # A glyph made an emoji by the selector after it (⏸️, 🛠️, ⚠️) is drawn
  # two cells wide by the font; whether the terminal advances one cell or
  # two for it is the terminal's choice, so the measure is calibrated from
  # the terminal's answer (GlyphProbe) and assumed two until then. Under an
  # advance of one the gap after such a glyph is two spaces, so one blank
  # cell shows before what follows; under two it is one, as after any glyph.
  test "gap: after #{glyph.inspect} is #{gap.inspect} with the selector advancing two cells" do
    Expect
    Dev::Plan::DisplayWidth.gap(glyph) == gap

    Where
    glyph | gap
    "⏸️"  | " "
    "🛠️"  | " "
    "⚠️"  | " "
    "⏳"   | " "
    "✅"   | " "
    "✋"   | " "
    "x"   | " "
  end

  test "calibrated to a terminal that advances one cell for a selector glyph, the glyph is one cell and its gap two spaces; a glyph wide by default is untouched" do
    When
    Dev::Plan::DisplayWidth.calibrate(1)

    Then
    Dev::Plan::DisplayWidth.cells("⏸️") == 1
    Dev::Plan::DisplayWidth.cells("⏸️ held x") == 8
    Dev::Plan::DisplayWidth.cells("⏳") == 2
    Dev::Plan::DisplayWidth.gap("⏸️") == "  "
    Dev::Plan::DisplayWidth.gap("⏳") == " "
    Dev::Plan::DisplayWidth.cells("⏸️#{Dev::Plan::DisplayWidth.gap("⏸️")}held") == Dev::Plan::DisplayWidth.cells("⏳#{Dev::Plan::DisplayWidth.gap("⏳")}held")

    Cleanup
    Dev::Plan::DisplayWidth.calibrate(Dev::Plan::DisplayWidth::DEFAULT_SELECTOR_ADVANCE)
  end

  test "calibrate takes one or two cells and refuses anything else" do
    When
    error = assert_raises(ArgumentError) { Dev::Plan::DisplayWidth.calibrate(3) }

    Then
    error.message == "a selector glyph advances one cell or two, not 3"
    Dev::Plan::DisplayWidth.cells("⏸️") == 2
  end

  test "fit: #{text.inspect} in #{width} cells is #{fitted.inspect} — whole when it fits, else cut to the width with the ellipsis, a glyph never split (dev#1155)" do
    Expect
    Dev::Plan::DisplayWidth.fit(text, width) == fitted
    Dev::Plan::DisplayWidth.cells(fitted) <= width

    Where
    text            | width | fitted
    "abc"           | 3     | "abc"
    "abc"           | 10    | "abc"
    "abcdef"        | 4     | "abc…"
    "abcdef"        | 1     | "…"
    "abcdef"        | 0     | ""
    "⏳ running x"  | 5     | "⏳ r…"
    "a⏳b"          | 3     | "a…"
    "🛠️ built"     | 4     | "🛠️ …"
  end
end
