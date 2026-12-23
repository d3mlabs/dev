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
    "🛠️ done"    | 7
    "⏸️ held x"  | 9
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
