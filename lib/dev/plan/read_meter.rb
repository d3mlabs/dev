# typed: strict
# frozen_string_literal: true

require "dev/value_equality"

module Dev
  module Plan
    # The read meter (plans#136, *the meter is the query's own `rateLimit`,
    # tallied per pass*): what a store's reads cost against the login's
    # hour, as each query's own answer says it. The store records every
    # answer's `rateLimit { cost remaining resetAt }`; the meter sums the
    # costs until it is reset and keeps the latest answer's `remaining`
    # and reset — the REST `rate_limit` resource lags by minutes, the
    # query's own answer is exact and costs nothing to ask. One meter is
    # shared between the store that writes it and the driver that reads
    # it once per pass: the driver resets the sum at a pass's start and
    # reads the budget at its end, so the cost is the pass's; the latest
    # answer outlives the reset, since the hour it describes does.
    class ReadMeter
      extend T::Sig

      # The budget as the meter stands: the points summed since the last
      # reset, and the hour as the last answer described it.
      class Budget
        extend T::Sig
        include Dev::ValueEquality::Derived

        # @return [Integer] the points the reads since the last reset were charged
        sig { returns(Integer) }
        attr_reader :cost

        # @return [Integer] the points left in the hour, as the last answer said
        sig { returns(Integer) }
        attr_reader :remaining

        # @return [Time] when the hour's points are whole again, as the last answer said
        sig { returns(Time) }
        attr_reader :resets_at

        # @param cost [Integer]
        # @param remaining [Integer]
        # @param resets_at [Time]
        sig { params(cost: Integer, remaining: Integer, resets_at: Time).void }
        def initialize(cost:, remaining:, resets_at:)
          @cost = cost
          @remaining = remaining
          @resets_at = resets_at
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [cost, remaining, resets_at]
        end
      end

      sig { void }
      def initialize
        @cost = T.let(0, Integer)
        @latest = T.let(nil, T.nilable(Budget))
      end

      # One query's answer.
      #
      # @param cost [Integer] the points the query was charged
      # @param remaining [Integer] the points left in the hour after it
      # @param resets_at [Time] when the hour's points are whole again
      # @return [void]
      sig { params(cost: Integer, remaining: Integer, resets_at: Time).void }
      def record(cost:, remaining:, resets_at:)
        @cost += cost
        @latest = Budget.new(cost: cost, remaining: remaining, resets_at: resets_at)
      end

      # @return [Budget, nil] the sum since the last reset with the latest
      #   answer's remaining and reset; nil while no answer has been recorded
      sig { returns(T.nilable(Budget)) }
      def budget
        latest = @latest
        return nil if latest.nil?

        Budget.new(cost: @cost, remaining: latest.remaining, resets_at: latest.resets_at)
      end

      # Start a pass's tally: the sum back to zero, the latest answer kept.
      #
      # @return [void]
      sig { void }
      def reset
        @cost = 0
      end
    end
  end
end
