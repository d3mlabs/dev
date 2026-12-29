# typed: strict
# frozen_string_literal: true

module Dev
  module Plan
    # The pacing rule (plans#136, *pacing moves the next pass, never
    # changes the pass*): the tick a watching driver waits next, given
    # what the hour has left, what this pass cost, the tick the loop
    # would otherwise wait (the normal tick, or the idle stretch of
    # dev#1222) and how long the hour has to run. The passes that tick
    # would make before the reset are counted and priced at this pass's
    # cost; when they cost more than the remainder less a fifth — kept
    # back because the login is also the operator's: a `graph --check`,
    # a `push`, a second board — the tick becomes the window to the reset
    # spread over the passes the remainder does afford, and when it
    # affords none, the reset itself. A tick is never past the reset:
    # the hour's points are whole again there, and the normal tick with
    # them. A pure function of its four inputs — no clock, no store, no
    # settings — so a table tests it whole.
    class Pacing
      extend T::Sig

      # The share of the remainder kept back for the operator's own reads.
      RESERVE = T.let(Rational(1, 5), Rational)

      # The tick to wait next.
      #
      # @param remaining [Integer] the points left in the hour, as the last answer said
      # @param cost [Integer] what this pass's reads cost
      # @param tick [Integer] the seconds the loop would otherwise wait
      # @param seconds_to_reset [Integer] how long until the hour's points are whole again
      # @return [Integer] `tick` when its passes fit in the remainder less
      #   the reserve; else the least tick whose passes do, never past the
      #   reset; `tick` unchanged once the reset has passed
      sig { params(remaining: Integer, cost: Integer, tick: Integer, seconds_to_reset: Integer).returns(Integer) }
      def tick(remaining:, cost:, tick:, seconds_to_reset:)
        return tick if seconds_to_reset <= 0

        affordable = remaining - (remaining * RESERVE).ceil
        passes = seconds_to_reset / tick
        return [tick, seconds_to_reset].min if passes * cost <= affordable

        affordable_passes = affordable / cost
        return seconds_to_reset if affordable_passes.zero?

        Rational(seconds_to_reset, affordable_passes).ceil
      end
    end
  end
end
