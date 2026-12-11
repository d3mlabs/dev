# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"

module Dev
  module Lifecycle
    # A size in bytes as dev.yml and the CLI spell one: `2GiB`, `500MiB`, or
    # a bare integer. Binary units only (`KiB`, `MiB`, `GiB`, `TiB`).
    class ByteSize < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A string that is not an integer followed by one of the units.
      class InvalidByteSizeError < ArgumentError; end

      UNITS = T.let(
        { "B" => 1, "KiB" => 1024, "MiB" => 1024**2, "GiB" => 1024**3, "TiB" => 1024**4 }.freeze,
        T::Hash[String, Integer],
      )
      PATTERN = /\A(\d+)\s*(#{UNITS.keys.join("|")})?\z/

      const :bytes, Integer

      class << self
        extend T::Sig

        # @param text [String] e.g. "2GiB"; a bare integer is bytes
        # @return [ByteSize]
        # @raise [InvalidByteSizeError]
        sig { params(text: String).returns(ByteSize) }
        def parse(text)
          match = PATTERN.match(text.strip)
          unless match && Integer(T.must(match[1])).positive?
            raise InvalidByteSizeError,
              "#{text.inspect} is not a size: a positive integer with one of #{UNITS.keys.join(", ")} (2GiB, 500MiB)"
          end

          new(bytes: Integer(T.must(match[1])) * UNITS.fetch(match[2] || "B"))
        end
      end

      # The largest unit that divides the size exactly, so `2GiB` reads
      # back as written.
      #
      # @return [String]
      sig { returns(String) }
      def to_s
        unit, factor = T.must(UNITS.reverse_each.find { |_unit, factor| (bytes % factor).zero? })
        "#{bytes / factor}#{unit == "B" ? "" : unit}"
      end

      # The size as a report reads it: the largest unit it reaches, to
      # three figures — `67 GiB`, `2.1 GiB`, `807 MiB`, `0 B`.
      #
      # @return [String]
      sig { returns(String) }
      def approximate
        unit, factor = T.must(UNITS.reverse_each.find { |_unit, per_unit| bytes >= per_unit } || UNITS.first)
        value = bytes.to_f / factor
        number = factor == 1 || value >= 10 ? value.round.to_s : Kernel.format("%.1f", value)
        "#{number} #{unit}"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [bytes]
      end
    end
  end
end
