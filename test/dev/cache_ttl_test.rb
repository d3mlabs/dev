# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/cache_ttl"

transform!(RSpock::AST::Transformation)
class Dev::CacheTtlTest < Minitest::Test
  test "parse reads a count and a unit, or a bare zero: #{text.inspect}" do
    Expect
    Dev::CacheTtl.parse(text).seconds == seconds

    Where
    text   | seconds
    "7d"   | 7 * 24 * 60 * 60
    "12h"  | 12 * 60 * 60
    "30m"  | 30 * 60
    "90s"  | 90
    "0"    | 0
    "0d"   | 0
    " 1d " | 24 * 60 * 60
  end

  test "parse refuses what is not a TTL, naming the spelling: #{text.inspect}" do
    Expect
    error = assert_raises(Dev::CacheTtl::InvalidError) { Dev::CacheTtl.parse(text) }
    error.message.include?(text.inspect)

    Where
    text  | _
    "7"   | nil
    "1w"  | nil
    "-1d" | nil
    "d"   | nil
    ""    | nil
    "7 d" | nil
  end

  test "the default is a week, and the constants compare by value" do
    Expect
    Dev::CacheTtl::DEFAULT == Dev::CacheTtl.parse("7d")
    Dev::CacheTtl::ZERO == Dev::CacheTtl.new(0)
    Dev::CacheTtl::DEFAULT != Dev::CacheTtl::ZERO
    { Dev::CacheTtl.parse("1d") => :a }.key?(Dev::CacheTtl.parse("24h"))
  end

  test "expired? is whether the last use is older than the TTL; a zero TTL expires every past use and keeps this instant" do
    Given "a moment"
    now = Time.at(1_700_000_000)

    Expect
    !Dev::CacheTtl.parse("1h").expired?(now - 3600, now:)
    Dev::CacheTtl.parse("1h").expired?(now - 3601, now:)
    Dev::CacheTtl::ZERO.expired?(now - 1, now:)
    !Dev::CacheTtl::ZERO.expired?(now, now:)
  end

  test "to_s spells the span in the largest unit that divides it: #{seconds}" do
    Expect
    Dev::CacheTtl.new(seconds).to_s == text

    Where
    seconds          | text
    7 * 24 * 60 * 60 | "7d"
    36 * 60 * 60     | "36h"
    90 * 60          | "90m"
    45               | "45s"
    0                | "0"
  end
end
