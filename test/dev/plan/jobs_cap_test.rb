# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

# The cap on a `--local` build's concurrent passes: `--jobs` over the
# machine's `plan.jobs` over no cap at all (dev#1153).
transform!(RSpock::AST::Transformation)
class Dev::Plan::JobsCapTest < Minitest::Test
  JobsCap = Dev::Plan::JobsCap

  test "resolve with --jobs #{flag.inspect} and plan.jobs #{setting.inspect} is #{expected_limit.inspect} from #{expected_source.serialize}, printed `#{printed}`" do
    When
    cap = JobsCap.resolve(flag: flag, setting: setting)

    Then
    cap == JobsCap.new(limit: expected_limit, source: expected_source)
    cap.capped? == !expected_limit.nil?
    cap.to_s == printed

    Where
    flag | setting | expected_limit | expected_source           | printed
    nil  | nil     | nil            | JobsCap::Source::Frontier | "all ready"
    nil  | 2       | 2              | JobsCap::Source::Setting  | "2 (plan.jobs)"
    3    | nil     | 3              | JobsCap::Source::Flag     | "3 (--jobs)"
    3    | 2       | 3              | JobsCap::Source::Flag     | "3 (--jobs)"
  end

  test "the setting's source is spelled as the key `dev config set` takes, so the dry line names what to change" do
    Expect
    JobsCap::Source::Setting.serialize == Dev::Settings::PLAN_JOBS_KEY
    JobsCap::Source::Setting.serialize == "plan.jobs"
  end

  test "a cap is a value: equal by limit and source, and no more" do
    Expect
    assert_value_semantics JobsCap.new(limit: 2, source: JobsCap::Source::Setting),
      equal_to: JobsCap.resolve(flag: nil, setting: 2),
      unequal_to: [JobsCap.new(limit: 3, source: JobsCap::Source::Setting), JobsCap.new(limit: 2, source: JobsCap::Source::Flag)]
  end
end
