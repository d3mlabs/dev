# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"

module Dev
  module Fleet
    # How long a fleet's deploy watches the hosts' runs before it ends,
    # naming each that has not finished: a span of seconds, spelled as a
    # count and a unit (`5m`, `2h`, `90s`) — the `--wait` of `dev deploy
    # runners`, or the channel's `wait:` in dev.yml. Five minutes unless
    # said otherwise: long enough for a host that is on to download the
    # plan and apply it, short enough that a host that is off is named
    # rather than waited for; `2h` sits through a drain.
    class WaitWindow
      extend T::Sig
      include ValueEquality::Derived

      # A spelling that is not a count and a unit.
      class MalformedWaitError < ArgumentError; end

      SECONDS_PER_UNIT = T.let({ "s" => 1, "m" => 60, "h" => 60 * 60 }.freeze, T::Hash[String, Integer])
      SPELLING = T.let(/\A(\d+)([smh])\z/, Regexp)
      DEFAULT_SPELLING = "5m"

      # @return [Integer]
      sig { returns(Integer) }
      attr_reader :seconds

      # @param seconds [Integer] positive
      # @raise [MalformedWaitError] zero or negative: a deploy watches for some time or not at all, and not at all is no option
      sig { params(seconds: Integer).void }
      def initialize(seconds)
        raise MalformedWaitError, "a wait is a positive span, not #{seconds}s" unless seconds.positive?

        @seconds = seconds
      end

      class << self
        extend T::Sig

        # @param text [String] `5m`, `2h`, `90s`
        # @return [WaitWindow]
        # @raise [MalformedWaitError]
        sig { params(text: String).returns(WaitWindow) }
        def parse(text)
          match = SPELLING.match(text.strip)
          raise MalformedWaitError, "#{text.inspect} is not a wait — spell one as a count and a unit (5m, 2h, 90s)" unless match

          new(Integer(T.must(match[1])) * SECONDS_PER_UNIT.fetch(T.must(match[2])))
        end

        # @return [WaitWindow] five minutes
        sig { returns(WaitWindow) }
        def default
          parse(DEFAULT_SPELLING)
        end
      end

      # The largest unit that divides the span: `2h`, `90m`, `45s`.
      #
      # @return [String]
      sig { returns(String) }
      def to_s
        unit, per = T.must(SECONDS_PER_UNIT.reverse_each.find { |_unit, per_unit| (@seconds % per_unit).zero? })
        "#{@seconds / per}#{unit}"
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@seconds]
      end
    end
  end
end
