# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "stringio"

module Dev
  # Rows of a report laid out in columns: every column but the last padded
  # to its widest cell, a numeric-looking column (sizes) right-aligned,
  # the rest left. A column every row leaves nil is not printed.
  module AlignedRows
    extend T::Sig

    GAP = "  "

    class << self
      extend T::Sig

      # @param out [IO, StringIO]
      # @param rows [Array<Array<String, nil>>] cells; nil is an empty cell
      # @param indent [String] before every row
      # @return [void]
      sig { params(out: T.any(IO, StringIO), rows: T::Array[T::Array[T.nilable(String)]], indent: String).void }
      def print(out, rows, indent: GAP)
        return if rows.empty?

        columns = rows.map(&:size).max.to_i
        kept = (0...columns).reject { |column| rows.all? { |row| row[column].nil? } }
        widths = kept.to_h { |column| [column, rows.map { |row| row[column].to_s.length }.max.to_i] }
        rows.each do |row|
          cells = kept.each_with_index.map do |column, index|
            cell = row[column].to_s
            next cell if index == kept.size - 1

            right_aligned?(rows, column) ? cell.rjust(widths.fetch(column)) : cell.ljust(widths.fetch(column))
          end
          out.puts "#{indent}#{cells.join(GAP).rstrip}"
        end
      end

      private

      # A column of sizes — every filled cell a number with a unit.
      sig { params(rows: T::Array[T::Array[T.nilable(String)]], column: Integer).returns(T::Boolean) }
      def right_aligned?(rows, column)
        rows.all? { |row| row[column].nil? || row[column].to_s.match?(/\A[\d.]+ ([KMGT]i)?B\z/) }
      end
    end
  end
end
