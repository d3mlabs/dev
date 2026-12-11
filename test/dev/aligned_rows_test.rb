# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/aligned_rows"
require "stringio"

transform!(RSpock::AST::Transformation)
class Dev::AlignedRowsTest < Minitest::Test
  test "columns pad to their widest cell, sizes right-align, the last column runs free, and a column no row fills is dropped" do
    Given "rows with a label, a size, and a verdict"
    out = StringIO.new
    rows = [
      ["gh/d3mlabs/unreal-engine/5.8.0-wine-8", "67 GiB", "root: this checkout's deps.lock"],
      ["gh/x/y/1", "807 MiB", "used 2d ago — next gc removes it"],
      ["steam/1690800/v1.4.0", "2.1 GiB", "mounted: dev-snappy"],
    ]

    When "printing with and without sizes, unindented"
    Dev::AlignedRows.print(out, rows, indent: "")
    sized = out.string
    out = StringIO.new
    Dev::AlignedRows.print(out, rows.map { |label, _size, verdict| [label, nil, verdict] }, indent: "")

    Then
    sized == <<~ROWS
      gh/d3mlabs/unreal-engine/5.8.0-wine-8   67 GiB  root: this checkout's deps.lock
      gh/x/y/1                               807 MiB  used 2d ago — next gc removes it
      steam/1690800/v1.4.0                   2.1 GiB  mounted: dev-snappy
    ROWS
    out.string == <<~ROWS
      gh/d3mlabs/unreal-engine/5.8.0-wine-8  root: this checkout's deps.lock
      gh/x/y/1                               used 2d ago — next gc removes it
      steam/1690800/v1.4.0                   mounted: dev-snappy
    ROWS
  end

  test "rows indent two spaces by default; a size the tool could not read ('?') keeps the column left-aligned; no rows print nothing" do
    Given
    out = StringIO.new

    When
    Dev::AlignedRows.print(out, [["a", "?", "x"], ["bb", "1 KiB", "y"]])
    Dev::AlignedRows.print(out, [])

    Then
    out.string == "  a   ?      x\n  bb  1 KiB  y\n"
  end
end
