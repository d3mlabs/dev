# typed: false
# frozen_string_literal: true

require "pathname"
require "tmpdir"
require "test_helper"
require "dev/plan/project_policy"

# The checkout's dev.yml `plan:` block, as a driver run from it reads it.
transform!(RSpock::AST::Transformation)
class Dev::Plan::ProjectPolicyTest < Minitest::Test
  test "the checkout's dev.yml `plan:` block names the watch tick, in seconds" do
    Given
    root = write_dev_yml(<<~YAML)
      name: demo
      plan:
        watch_tick: 90
    YAML

    When
    policy = Dev::Plan::ProjectPolicy.load(root)

    Then
    policy.watch_tick == 90
    policy == Dev::Plan::ProjectPolicy.new(watch_tick: 90)
  end

  test "no dev.yml, one without a `plan:` block, or a block without the key is the default policy: a thirty-second tick" do
    Expect
    Dev::Plan::ProjectPolicy::DEFAULT.watch_tick == 30
    Dev::Plan::ProjectPolicy.load(Pathname(Dir.mktmpdir("plan-policy-"))) == Dev::Plan::ProjectPolicy::DEFAULT
    Dev::Plan::ProjectPolicy.load(write_dev_yml("name: demo\n")) == Dev::Plan::ProjectPolicy::DEFAULT
    Dev::Plan::ProjectPolicy.load(write_dev_yml("name: demo\nplan:\n  watch_tick:\n")) == Dev::Plan::ProjectPolicy::DEFAULT
    Dev::Plan::ProjectPolicy.load(write_dev_yml("name: demo\nplan:\n")) == Dev::Plan::ProjectPolicy::DEFAULT
  end

  test "a block of the wrong shape, or a tick that is not a positive count of seconds, refuses naming the key" do
    When
    Dev::Plan::ProjectPolicy.parse(raw)

    Then
    error = raises Dev::Plan::ProjectPolicy::MalformedPolicyError
    error.message == message

    Where
    raw                         | message
    "fast"                      | "dev.yml `plan:` is a mapping (`watch_tick:`)"
    ["watch_tick"]              | "dev.yml `plan:` is a mapping (`watch_tick:`)"
    { "watch_tick" => 0 }       | "dev.yml `plan: watch_tick:` is `0`; it must be a positive count of seconds"
    { "watch_tick" => -5 }      | "dev.yml `plan: watch_tick:` is `-5`; it must be a positive count of seconds"
    { "watch_tick" => 2.5 }     | "dev.yml `plan: watch_tick:` is `2.5`; it must be a positive count of seconds"
    { "watch_tick" => "30" }    | "dev.yml `plan: watch_tick:` is `30`; it must be a positive count of seconds"
    { "watch_tick" => "1m" }    | "dev.yml `plan: watch_tick:` is `1m`; it must be a positive count of seconds"
  end

  private

  def write_dev_yml(content)
    root = Pathname(Dir.mktmpdir("plan-policy-"))
    (root / "dev.yml").write(content)
    root
  end
end
