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
    "⏸️"         | 1
    "🛠️"         | 1
    "\u{FE0F}"   | 0
    "\u{200D}"   | 0
    "✅ done"     | 7
    "⏸️ held x"  | 8
  end

  # A glyph made an emoji by the selector after it (⏸️, 🛠️, ⚠️) is drawn
  # two cells wide by the font but advances the terminal by its base's one
  # cell: it paints over the cell after it. The gap after such a glyph is
  # two spaces, so one blank cell shows before what follows; a glyph that
  # advances as wide as it draws is followed by one.
  test "gap: after #{glyph.inspect} is #{gap.inspect}" do
    Expect
    Dev::Plan::DisplayWidth.gap(glyph) == gap

    Where
    glyph | gap
    "⏸️"  | "  "
    "🛠️"  | "  "
    "⚠️"  | "  "
    "⏳"   | " "
    "✅"   | " "
    "✋"   | " "
    "x"   | " "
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
    "🛠️ built"     | 4     | "🛠️ b…"
  end
end
