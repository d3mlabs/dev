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
end
