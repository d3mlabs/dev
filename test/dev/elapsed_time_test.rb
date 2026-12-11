# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/elapsed_time"

transform!(RSpock::AST::Transformation)
class Dev::ElapsedTimeTest < Minitest::Test
  DAY = 24 * 60 * 60

  test "format spells a span in the largest unit under a day, then days, rounded down: #{seconds}" do
    Expect
    Dev::ElapsedTime.format(seconds) == text

    Where
    seconds        | text
    0              | "0m"
    59 * 60        | "59m"
    3600           | "1h"
    23 * 3600      | "23h"
    DAY            | "1d"
    (41 * DAY) + 7 | "41d"
    1.5 * DAY      | "1d"
  end
end
