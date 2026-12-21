# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../value_equality"

module Dev
  module Coverage
    # What a coverage run says about the source: per file, per line, how
    # many times the line ran — the one shape every report format reduces
    # to, and the seam a reader fills (LcovReader is the first). Paths are
    # relative to the repository root. A line absent from its file's
    # record is not coverable (a blank, a comment, a line the producer
    # skipped), and a file absent from the report was never instrumented
    # (a test, a document, a file the producer filtered); neither is a
    # miss. Exclusions stay in the producer: nothing here filters.
    class CoverageReport
      extend T::Sig
      include Dev::ValueEquality::Derived

      # line → how many times it ran
      Hits = T.type_alias { T::Hash[Integer, Integer] }
      # file, relative to the repository root → its coverable lines
      Files = T.type_alias { T::Hash[Pathname, Hits] }

      # The report's line total: of the lines it could cover, how many ran.
      class LineTotal < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :covered, Integer
        const :coverable, Integer

        # @return [Float] covered lines per hundred coverable; 0.0 for a
        #   report with no coverable line, which covers nothing
        sig { returns(Float) }
        def percent
          return 0.0 if coverable.zero?

          covered * 100.0 / coverable
        end

        # @return [String] "17139/29840 lines (57.4%)"
        sig { returns(String) }
        def to_s
          format("%<covered>d/%<coverable>d lines (%<percent>.1f%%)", covered:, coverable:, percent:)
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [covered, coverable]
        end
      end

      sig { returns(Files) }
      attr_reader :files

      # @param files [Hash{Pathname => Hash{Integer => Integer}}] file → line → hits
      sig { params(files: Files).void }
      def initialize(files:)
        @files = files
      end

      # How many times a line ran.
      #
      # @param path [Pathname] relative to the repository root
      # @param line [Integer] 1-based
      # @return [Integer, nil] nil when the line is not coverable: no
      #   record of it, or of its file
      sig { params(path: Pathname, line: Integer).returns(T.nilable(Integer)) }
      def hits(path, line)
        @files.dig(path, line)
      end

      # @return [LineTotal] over every coverable line of every file
      sig { returns(LineTotal) }
      def line_total
        hits = @files.values.flat_map(&:values)
        LineTotal.new(covered: hits.count(&:positive?), coverable: hits.size)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [files]
      end
    end
  end
end
