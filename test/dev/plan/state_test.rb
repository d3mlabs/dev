# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# A node's state owns its glyph (dev#1146): plans#104's node-state table,
# the one mapping every surface prints from.
transform!(RSpock::AST::Transformation)
class Dev::Plan::StateTest < Minitest::Test
  State = Dev::Plan::State

  test "#{state.serialize} reads as #{glyph} — plans#104's table, `ready` added by dev#1146's amendment" do
    Expect
    state.glyph == glyph

    Where
    state              | glyph
    State::Done        | "✅"
    State::NoChanges   | "➖"
    State::Built       | "🛠️"
    State::Running     | "⏳"
    State::Queued      | "🕒"
    State::Manual      | "✋"
    State::Blocked     | "⛔"
    State::Failed      | "❌"
    State::Held        | "⏸️"
    State::Busy        | "🔒"
    State::Unmarked    | "⌛"
    State::Placeholder | "⚠️"
    State::Ready       | "🟢"
    State::Rework      | "🔁"
    State::DrivenBy    | "🪪"
  end

  test "every member of the enum has a glyph, one emoji with its variation selector where the table writes one" do
    Expect
    State.values.size == 15
    State.values.all? { |state| state.glyph.match?(/\A\p{Emoji}\u{FE0F}?\z/) }
    State.values.select { |state| state.glyph.end_with?("\u{FE0F}") } == [State::Built, State::Held, State::Placeholder]
  end

  # dev#1338: `rework` is dispatched as `ready` is — the one other state
  # a driver starts a pass from.
  test "startable? is true of ready and rework alone — a driven-by node is another's to start (dev#1295)" do
    Expect
    State.values.select(&:startable?) == [State::Rework, State::Ready]
    !State::DrivenBy.finished?
    !State::DrivenBy.in_flight?
  end
end
