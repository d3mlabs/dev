# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# The state column a node's terminal line opens with (dev#1146): the
# glyph and the word, padded by display width so the ref column after it
# starts at one offset whatever the glyph.
transform!(RSpock::AST::Transformation)
class Dev::Plan::StateColumnTest < Minitest::Test
  State = Dev::Plan::State

  test "every state's cell is the column's width — the widest cell over the enum — and opens with glyph, space, word" do
    Given
    column = Dev::Plan::StateColumn.new
    cells = State.values.to_h { |state| [state, column.cell(state)] }

    Expect
    column.width == 14
    cells.values.all? { |cell| Dev::Plan::DisplayWidth.cells(cell) == column.width }
    cells.all? { |state, cell| cell.start_with?("#{state.glyph} #{state.serialize}") }
    cells.fetch(State::Placeholder) == "⚠️ placeholder"
    cells.fetch(State::Held) == "⏸️ held       "
    cells.fetch(State::Ready) == "🟢 ready      "
  end
end
