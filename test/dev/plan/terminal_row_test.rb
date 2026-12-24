# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# A row of the terminal view wraps under its title column (dev#1152): the
# glyph and the ref once, the title's words hanging, a link never cut.
transform!(RSpock::AST::Transformation)
class Dev::Plan::TerminalRowTest < Minitest::Test
  ROW = "🟢 ready       dev#1152  The terminal view reads as one frame, wrapped lines hang-indented — https://github.com/d3mlabs/dev/pull/1160"
  # The title column: the state column (14), a space, the ref (8), two spaces.
  TITLE_COLUMN = 25

  def row(text = ROW, indent: TITLE_COLUMN)
    Dev::Plan::TerminalRow.new(text: text, indent: indent)
  end

  test "with no edge the row is one line, as written" do
    Expect
    row.lines(nil) == [ROW]
  end

  # A node's reason — what blocks it, what holds it — is a line of its
  # own under the row, at the title column and opening with ↳, so a long
  # title never pushes it off the screen's edge. It wraps under its own
  # words, the ↳ once.
  test "a subline stands under the row at the title column, opening with ↳, and wraps under its own words" do
    Given
    blocked = Dev::Plan::TerminalRow.new(
      text: "⛔ blocked     dev#1152  Top", indent: TITLE_COLUMN,
      sublines: ["blocked by dev#2 (manual), ai-flow#4 (held by its plan)"],
    )

    Expect
    blocked.lines(nil) == [
      "⛔ blocked     dev#1152  Top",
      "                         ↳ blocked by dev#2 (manual), ai-flow#4 (held by its plan)",
    ]
    blocked.lines(60) == [
      "⛔ blocked     dev#1152  Top",
      "                         ↳ blocked by dev#2 (manual),",
      "                           ai-flow#4 (held by its plan)",
    ]
    blocked.lines(60).all? { |line| Dev::Plan::DisplayWidth.cells(line) <= 60 }
  end

  test "a row that fits is one line; a wider one continues under the title column, the glyph and the ref once, and no line is wider than the terminal" do
    Given
    width = 72

    When
    lines = row.lines(width)

    Then
    lines == [
      "🟢 ready       dev#1152  The terminal view reads as one frame, wrapped",
      "                         lines hang-indented —",
      "                         https://github.com/d3mlabs/dev/pull/1160",
    ]
    lines.all? { |line| Dev::Plan::DisplayWidth.cells(line) <= width }
    lines.count { |line| line.include?("dev#1152") } == 1
    row.lines(200) == [ROW]
  end

  test "a link that does not fit the line moves whole to its own continuation line, and one wider than the terminal stands alone rather than cut" do
    Given
    link = "https://github.com/d3mlabs/dev/pull/1160"
    narrow = row("🛠️  built       dev#7  Node — #{link}", indent: 22)

    When
    lines = narrow.lines(40)

    Then
    lines == ["🛠️  built       dev#7  Node —", "                      #{link}"]
    lines.none? { |line| line.include?("https://github.com/d3mlabs/dev/pull/1") && !line.end_with?(link) }
  end

  test "the break falls between words: the two-space gap stays on the line it ends and a continuation opens without it" do
    Given
    text = "⛔ blocked     dev#3  Top — blocked by dev#2 (manual), ai-flow#4 (held by its plan)"

    When
    lines = row(text, indent: 22).lines(50)

    Then
    lines == [
      "⛔ blocked     dev#3  Top — blocked by dev#2",
      "                      (manual), ai-flow#4 (held by",
      "                      its plan)",
    ]
    lines.map { |line| line.sub(/\A +/, "") }.join(" ") == text
    row("dev#3  Top", indent: 7).lines(8) == ["dev#3", "       Top"]
  end

  test "a width is in cells, markup resolved: a glyph's `{{v}}` is one cell and an emoji two" do
    Given
    dispatched = row("{{v}} dispatched dev#7 of plans#1 — 20261221T120000Z-abcd", indent: 2)

    Expect
    dispatched.lines(31) == ["{{v}} dispatched dev#7 of plans#1 —", "  20261221T120000Z-abcd"]
    dispatched.lines(30) == ["{{v}} dispatched dev#7 of plans#1", "  — 20261221T120000Z-abcd"]
    row("⏳ running     dev#7  Node", indent: 22).lines(26) == ["⏳ running     dev#7  Node"]
    row("⏳ running     dev#7  Node", indent: 22).lines(25) == ["⏳ running     dev#7", "                      Node"]
  end

  test "a title column beyond the terminal's edge hangs at the margin instead of leaving no room for a word" do
    Expect
    row("🟢 ready       dev#1152  Long title here", indent: 25).lines(20) == ["🟢 ready", "dev#1152  Long title", "here"]
  end
end
