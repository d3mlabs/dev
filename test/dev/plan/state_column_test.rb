# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# The state column a node's terminal line opens with (dev#1146): the
# glyph, its gap and the word, padded by display width so the ref column
# after it starts at one offset whatever the glyph.
transform!(RSpock::AST::Transformation)
class Dev::Plan::StateColumnTest < Minitest::Test
  State = Dev::Plan::State
  Standing = Dev::Plan::PullRequest::Standing

  test "every state's cell is the column's width — the widest cell over the enum — and opens with glyph, gap, word" do
    Given
    column = Dev::Plan::StateColumn.new
    cells = State.values.to_h { |state| [state, column.cell(state)] }

    Expect
    column.width == 14
    cells.values.all? { |cell| Dev::Plan::DisplayWidth.cells(cell) == column.width }
    cells.all? { |state, cell| cell.start_with?("#{state.glyph}#{Dev::Plan::DisplayWidth.gap(state.glyph)}#{state.serialize}") }
    cells.fetch(State::Placeholder) == "⚠️ placeholder"
    cells.fetch(State::Ready) == "🟢 ready      "
  end

  # dev#1180's PR row shares the column; plans#128's `💥 conflicting` is as
  # wide as `⚠️ placeholder`, the widest state, and the column is measured
  # over both enums so no standing can outgrow it.
  test "every standing's cell is the column's width and opens with glyph, gap, word" do
    Given
    column = Dev::Plan::StateColumn.new
    cells = Standing.values.to_h { |standing| [standing, column.standing_cell(standing)] }

    Expect
    column.width == 14
    cells.values.all? { |cell| Dev::Plan::DisplayWidth.cells(cell) == column.width }
    cells.all? { |standing, cell| cell.start_with?("#{standing.glyph}#{Dev::Plan::DisplayWidth.gap(standing.glyph)}#{standing.serialize}") }
    cells.fetch(Standing::Conflicting) == "💥 conflicting"
    cells.fetch(Standing::Red) == "❌ red        "
  end

  # ⏸️ advances the terminal one cell and is drawn over two: a single space
  # after it is painted over, and a column measured as if it advanced two
  # came out one cell short on held rows. Its gap is two spaces and the
  # cell still measures the column's width.
  test "a held cell leaves a blank cell between the glyph and the word" do
    Expect
    Dev::Plan::StateColumn.new.cell(State::Held) == "⏸️ held       "
  end
end
