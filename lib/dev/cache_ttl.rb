# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Dev
  # How long an unused cache entry stays before `dev cache gc` reclaims it:
  # a span of seconds, spelled on the command line as a count and a unit
  # (`7d`, `12h`, `30m`, `90s`) or a bare `0`. Zero keeps nothing on age
  # alone — only what a lock roots or a job holds survives.
  class CacheTtl
    extend T::Sig

    # A spelling that is not a count and a unit.
    class InvalidError < StandardError; end

    SECONDS_PER_UNIT = T.let({ "s" => 1, "m" => 60, "h" => 60 * 60, "d" => 24 * 60 * 60 }.freeze, T::Hash[String, Integer])
    SPELLING = T.let(/\A(\d+)([smhd]?)\z/, Regexp)

    # @return [Integer]
    sig { returns(Integer) }
    attr_reader :seconds

    # @param seconds [Integer]
    sig { params(seconds: Integer).void }
    def initialize(seconds)
      raise ArgumentError, "a TTL is not negative: #{seconds}" if seconds.negative?

      @seconds = seconds
    end

    DEFAULT = T.let(new(7 * 24 * 60 * 60), CacheTtl)
    ZERO = T.let(new(0), CacheTtl)

    # @param text [String] `7d`, `12h`, `30m`, `90s`, or `0`
    # @return [CacheTtl]
    # @raise [InvalidError]
    sig { params(text: String).returns(CacheTtl) }
    def self.parse(text)
      match = SPELLING.match(text.strip)
      raise InvalidError, "#{text.inspect} is not a TTL — spell one as a count and a unit (7d, 12h, 30m, 90s), or 0" unless match

      count = Integer(T.must(match[1]))
      unit = T.must(match[2])
      raise InvalidError, "#{text.inspect} is not a TTL — a count needs a unit (7d, 12h, 30m, 90s) unless it is 0" if unit.empty? && count != 0

      new(count * SECONDS_PER_UNIT.fetch(unit.empty? ? "s" : unit))
    end

    # Whether something last used at the given time is past the TTL.
    #
    # @param last_used_at [Time]
    # @param now [Time]
    # @return [Boolean]
    sig { params(last_used_at: Time, now: Time).returns(T::Boolean) }
    def expired?(last_used_at, now: Time.now)
      now - last_used_at > @seconds
    end

    # The largest unit that divides the span: `7d`, `36h`, `90m`, `45s`, `0`.
    #
    # @return [String]
    sig { returns(String) }
    def to_s
      return "0" if @seconds.zero?

      unit, per = T.must(SECONDS_PER_UNIT.reverse_each.find { |_unit, per_unit| (@seconds % per_unit).zero? })
      "#{@seconds / per}#{unit}"
    end

    sig { params(other: T.anything).returns(T::Boolean) }
    def ==(other)
      other.is_a?(CacheTtl) && other.seconds == @seconds
    end
    alias eql? ==

    sig { returns(Integer) }
    def hash
      [self.class, @seconds].hash
    end
  end
end
