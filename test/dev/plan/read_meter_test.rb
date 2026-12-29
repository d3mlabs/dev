# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# The read meter (plans#136): every query's own `rateLimit` answer
# recorded, the costs summed until reset, the latest remaining and reset
# kept across it. The answers here are the blocks GitHub returned on
# 2026-12-29 for the plan query and the open-plans page.
transform!(RSpock::AST::Transformation)
class Dev::Plan::ReadMeterTest < Minitest::Test
  ReadMeter = Dev::Plan::ReadMeter
  RESET = Time.utc(2026, 12, 29, 12, 22, 35)
  LATER_RESET = Time.utc(2026, 12, 29, 13, 12, 34)

  test "a fresh meter has no budget; each answer adds its cost and replaces the remaining and reset" do
    Given
    meter = ReadMeter.new
    before = meter.budget

    When
    meter.record(cost: 1, remaining: 4377, resets_at: RESET)
    after_one = meter.budget
    meter.record(cost: 44, remaining: 4333, resets_at: RESET)
    after_two = meter.budget

    Then
    before.nil?
    after_one == ReadMeter::Budget.new(cost: 1, remaining: 4377, resets_at: RESET)
    after_two == ReadMeter::Budget.new(cost: 45, remaining: 4333, resets_at: RESET)
  end

  test "reset starts the sum over and keeps the latest answer: the hour it describes outlives the pass" do
    Given
    meter = ReadMeter.new
    meter.record(cost: 44, remaining: 4333, resets_at: RESET)

    When
    meter.reset
    cleared = meter.budget
    meter.record(cost: 44, remaining: 4823, resets_at: LATER_RESET)

    Then
    cleared == ReadMeter::Budget.new(cost: 0, remaining: 4333, resets_at: RESET)
    meter.budget == ReadMeter::Budget.new(cost: 44, remaining: 4823, resets_at: LATER_RESET)
  end

  test "a budget is a value: equal by cost, remaining and reset, and no more" do
    Expect
    assert_value_semantics ReadMeter::Budget.new(cost: 45, remaining: 4333, resets_at: RESET),
      equal_to: ReadMeter::Budget.new(cost: 45, remaining: 4333, resets_at: Time.utc(2026, 12, 29, 12, 22, 35)),
      unequal_to: [
        ReadMeter::Budget.new(cost: 44, remaining: 4333, resets_at: RESET),
        ReadMeter::Budget.new(cost: 45, remaining: 4377, resets_at: RESET),
        ReadMeter::Budget.new(cost: 45, remaining: 4333, resets_at: LATER_RESET),
      ]
  end
end
