# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# The pacing rule (plans#136): (remaining, cost, tick, time to reset) →
# the tick to wait next — a pure function, tabled whole, with no clock,
# store or settings behind it. The costs are the ones GitHub charged the
# plan query on 2026-12-29 (44) and a sized one would (31).
transform!(RSpock::AST::Transformation)
class Dev::Plan::PacingTest < Minitest::Test
  test "the tick is #{label}: (#{remaining} left, #{cost} a pass, #{tick} s, #{seconds_to_reset} s to the reset) → #{paced} s" do
    Expect
    Dev::Plan::Pacing::RESERVE == Rational(1, 5)
    Dev::Plan::Pacing.new.tick(remaining: remaining, cost: cost, tick: tick, seconds_to_reset: seconds_to_reset) == paced

    Where
    label                                                                            | remaining | cost | tick | seconds_to_reset | paced
    "the normal tick when the remainder affords its passes to the reset"             | 5000      | 31   | 30   | 3600             | 30
    "the normal tick when the passes cost exactly the remainder less a fifth"        | 200       | 40   | 30   | 120              | 30
    "stretched when the passes cost one point more than the remainder less a fifth"  | 200       | 40   | 30   | 150              | 38
    "the window spread over the passes the remainder affords"                        | 180       | 44   | 30   | 3600             | 1200
    "stretched further than the idle stretch when that still spends too much"        | 180       | 44   | 240  | 3600             | 1200
    "the idle stretch, kept, when it already fits"                                   | 1000      | 44   | 240  | 3600             | 240
    "the reset itself when the remainder affords no pass"                            | 40        | 44   | 30   | 600              | 600
    "the reset itself when the one pass it affords is there"                         | 100       | 44   | 30   | 90               | 90
    "cut to the reset when the normal tick would cross it"                           | 5000      | 44   | 30   | 20               | 20
    "cut to the reset when the idle stretch would cross it"                          | 5000      | 44   | 240  | 80               | 80
    "the normal tick when a pass cost nothing"                                       | 0         | 0    | 30   | 3600             | 30
    "the normal tick once the reset is now"                                          | 40        | 44   | 30   | 0                | 30
    "the normal tick once the reset has passed"                                      | 40        | 44   | 30   | -5               | 30
  end
end
