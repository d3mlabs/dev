# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../value_equality"

module Dev
  module Coverage
    # The lines a diff adds or changes: per file, relative to the repository
    # root, the line numbers on the new side of every hunk — what a unified
    # diff spells as `@@ -a,b +c,d @@`, lines c through c+d-1 — read from
    # the text `git diff -U0` prints. A deleted file has no new side and a
    # binary file no hunks; neither is in the patch. Pure data: where the
    # diff comes from, and what else counts as added, is GitPatch's.
    class Patch
      extend T::Sig
      include Dev::ValueEquality::Derived

      # file → its added or changed lines, ascending
      Lines = T.type_alias { T::Hash[Pathname, T::Array[Integer]] }

      OLD_FILE_HEADER = "--- "
      NEW_FILE_HEADER = "+++ "
      # git's prefix on the new side (`--dst-prefix`), stripped from the header.
      NEW_FILE_PREFIX = "b/"
      # The new side of a deleted file.
      DEV_NULL = "/dev/null"
      # git appends a tab to a header whose path contains a space.
      HEADER_SUFFIX = "\t"
      HUNK_HEADER = /\A@@ -\d+(?:,\d+)? \+(?<start>\d+)(?:,(?<count>\d+))? @@/

      class << self
        extend T::Sig

        # Read a unified diff. A `+++ ` header counts only right after a
        # `--- ` one, so an added line whose text begins with `++ ` is
        # never taken for a file.
        #
        # @param diff [String] as `git diff -U0` prints it
        # @return [Patch] the files with at least one added or changed line
        sig { params(diff: String).returns(Patch) }
        def parse(diff)
          lines = T.let({}, Lines)
          current = T.let(nil, T.nilable(Pathname))
          previous = T.let(nil, T.nilable(String))
          diff.each_line(chomp: true) do |line|
            if line.start_with?(NEW_FILE_HEADER) && previous&.start_with?(OLD_FILE_HEADER)
              current = new_file(line)
              lines[current] ||= [] if current
            elsif (hunk = HUNK_HEADER.match(line)) && current
              lines.fetch(current).concat(hunk_lines(hunk))
            end
            previous = line
          end
          new(lines: lines.reject { |_path, numbers| numbers.empty? })
        end

        private

        # @param header [String] a `+++ ` line
        # @return [Pathname, nil] the file on the new side; nil for a deletion
        sig { params(header: String).returns(T.nilable(Pathname)) }
        def new_file(header)
          name = header.delete_prefix(NEW_FILE_HEADER).chomp(HEADER_SUFFIX)
          return nil if name == DEV_NULL

          Pathname(name.delete_prefix(NEW_FILE_PREFIX))
        end

        # @param hunk [MatchData] a HUNK_HEADER match
        # @return [Array<Integer>] the new side's lines; none for a pure deletion
        sig { params(hunk: MatchData).returns(T::Array[Integer]) }
        def hunk_lines(hunk)
          start = Integer(T.must(hunk[:start]))
          count = hunk[:count] ? Integer(T.must(hunk[:count])) : 1
          (start...(start + count)).to_a
        end
      end

      sig { returns(Lines) }
      attr_reader :lines

      # @param lines [Hash{Pathname => Array<Integer>}] file → its lines
      sig { params(lines: Lines).void }
      def initialize(lines:)
        @lines = lines
      end

      # @return [Array<Pathname>] the files with a line in the patch
      sig { returns(T::Array[Pathname]) }
      def files
        @lines.keys
      end

      # Every line of the patch as a location, file by file in patch order.
      #
      # @return [Array<Array(Pathname, Integer)>] file and line
      sig { returns(T::Array[[Pathname, Integer]]) }
      def locations
        @lines.flat_map { |path, numbers| numbers.map { |number| [path, number] } }
      end

      # @return [Integer] how many lines the patch adds or changes
      sig { returns(Integer) }
      def size
        @lines.values.sum(&:size)
      end

      # @return [Boolean]
      sig { returns(T::Boolean) }
      def empty?
        @lines.empty?
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [lines]
      end
    end
  end
end
