# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "coverage_report"

module Dev
  module Coverage
    # Reads an LCOV tracefile into a CoverageReport. The format is line
    # records: `SF:<path>` opens a source file, `DA:<line>,<hits>[,<checksum>]`
    # gives one coverable line, `end_of_record` closes the file; every
    # other record (`FN:`, `BRDA:`, `LH:`, …) is a fact about functions,
    # branches or totals and is passed over. A file recorded twice (two
    # tracefiles concatenated) has its hits summed, as `lcov -a` sums them.
    #
    # `SF:` paths are relativised against the repository root: relative
    # ones (`./lib/x.rb`, what simplecov-lcov writes) as they are, absolute
    # ones (what llvm-cov writes) by stripping the root — the root as
    # given or resolved, since a producer may have written the resolved
    # path. A record outside the root was written for another tree and is
    # refused.
    #
    # Stateless: reusable across reports, inputs arrive as method arguments.
    class LcovReader
      extend T::Sig

      # An `SF:` names a file outside the repository root.
      class RecordOutsideRootError < RuntimeError; end

      # A `DA:` outside any `SF:` record, or one that is not `DA:<line>,<hits>`.
      class MalformedReportError < RuntimeError; end

      SOURCE_FILE = "SF:"
      LINE_DATA = "DA:"
      # `DA:<line>,<hits>[,<checksum>]`: a line is 1-based and hits are never negative.
      LINE_DATA_RECORD = /\ADA:(?<line>[1-9]\d*),(?<hits>\d+)(?:,[^,]*)?\z/
      END_OF_RECORD = "end_of_record"
      PARENT = ".."

      # @param path [Pathname] the tracefile
      # @param root [Pathname] the repository root every `SF:` is read against
      # @return [CoverageReport]
      # @raise [RecordOutsideRootError]
      # @raise [MalformedReportError]
      sig { params(path: Pathname, root: Pathname).returns(CoverageReport) }
      def read(path, root:)
        files = T.let({}, CoverageReport::Files)
        current = T.let(nil, T.nilable(CoverageReport::Hits))
        File.foreach(path, chomp: true).with_index(1) do |line, number|
          if line.start_with?(SOURCE_FILE)
            current = files[relativise(line.delete_prefix(SOURCE_FILE), root:, path:)] ||= {}
          elsif line.start_with?(LINE_DATA)
            raise MalformedReportError, "#{path}:#{number}: a DA: record outside any SF: record" if current.nil?

            line_number, hits = parse_line_data(line, path:, number:)
            current[line_number] = current.fetch(line_number, 0) + hits
          elsif line == END_OF_RECORD
            current = nil
          end
        end
        CoverageReport.new(files:)
      end

      private

      # `DA:<line>,<hits>[,<checksum>]` → the line and its hits.
      #
      # @param line [String] the record
      # @param path [Pathname] the tracefile, for the message
      # @param number [Integer] the record's line in the tracefile, for the message
      # @return [Array(Integer, Integer)]
      # @raise [MalformedReportError]
      sig { params(line: String, path: Pathname, number: Integer).returns([Integer, Integer]) }
      def parse_line_data(line, path:, number:)
        match = LINE_DATA_RECORD.match(line)
        raise MalformedReportError, "#{path}:#{number}: #{line.inspect} is not `DA:<line>,<hits>`" if match.nil?

        [Integer(T.must(match[:line])), Integer(T.must(match[:hits]))]
      end

      # The `SF:` path relative to the root.
      #
      # @param source [String] the path as the record spells it
      # @param root [Pathname]
      # @param path [Pathname] the tracefile, for the message
      # @return [Pathname] relative, cleaned
      # @raise [RecordOutsideRootError]
      sig { params(source: String, root: Pathname, path: Pathname).returns(Pathname) }
      def relativise(source, root:, path:)
        recorded = Pathname(source.strip).cleanpath
        relative = recorded.relative? ? recorded : relative_to_root(recorded, root)
        return relative unless relative.nil? || relative.each_filename.first == PARENT

        raise RecordOutsideRootError, "#{path}: SF:#{source} is outside the repository root #{root}"
      end

      # An absolute path against the root as given and as resolved.
      #
      # @param absolute [Pathname]
      # @param root [Pathname]
      # @return [Pathname, nil] the first form under which the path lies
      #   within the root; nil when neither
      sig { params(absolute: Pathname, root: Pathname).returns(T.nilable(Pathname)) }
      def relative_to_root(absolute, root)
        bases = [root.expand_path]
        bases << root.realpath if root.exist?
        bases.uniq.each do |base|
          relative = absolute.relative_path_from(base)
          return relative unless relative.each_filename.first == PARENT
        end
        nil
      end
    end
  end
end
