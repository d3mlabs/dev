# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "support/recording_publisher"
require "time"

# The publisher port's defaults (dev#1084): a publisher adds no flag to
# `deploy` and reads nothing back of a deploy unless it says otherwise,
# and a publish that did part of its work ends in IncompleteError with
# what landed riding along.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::PublisherTest < Minitest::Test
  def deployment
    record = Dev::Lifecycle::DeploymentRecord.new(
      channel: "recording", ref: "v1.2.0", track: Dev::Lifecycle::Track::Live, state: Dev::Lifecycle::DeploymentState::Success,
      description: "recorded", builds: [],
    )
    Dev::Lifecycle::Deployment.new(record:, id: 41, created_at: Time.utc(2026, 12, 31, 18, 0, 0), url: "https://api.github.com/repos/o/r/deployments/41")
  end

  test "a publisher adds no flag and reads nothing back by default" do
    Given
    publisher = RecordingPublisher.new

    Expect
    publisher.flags == []
    publisher.status(deployment) == []
  end

  test "an IncompleteError says why the deploy is not whole and carries the receipt of what landed" do
    Given
    receipt = Dev::Lifecycle::Receipt.new(summary: "applied on mac1", facts: { "hosts" => { "mac2" => { "joined" => false } } })

    When
    error = Dev::Lifecycle::Publisher::IncompleteError.new("mac2 not joined", receipt:)

    Then
    error.message == "mac2 not joined"
    error.receipt == receipt
    error.is_a?(RuntimeError)
  end

  test "a publisher flag names the flag as typed, the option it sets and what it does, and compares by them" do
    Given
    flag = Dev::Lifecycle::PublisherFlag.new(name: "--wait", option: "wait", desc: "how long to watch")

    Expect
    flag.name == "--wait" && flag.option == "wait" && flag.desc == "how long to watch"
    flag == Dev::Lifecycle::PublisherFlag.new(name: "--wait", option: "wait", desc: "how long to watch")
    flag.hash == Dev::Lifecycle::PublisherFlag.new(name: "--wait", option: "wait", desc: "how long to watch").hash
    flag != Dev::Lifecycle::PublisherFlag.new(name: "--wait", option: "window", desc: "how long to watch")
  end
end
