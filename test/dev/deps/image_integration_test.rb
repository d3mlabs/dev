# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/recording_ui"
require "dev/deps/dependency"
require "dev/deps/image_integration"
require "dev/deps/lockfile"
require "dev/environment_image"

transform!(RSpock::AST::Transformation)
class Dev::Deps::ImageIntegrationTest < Minitest::Test
  FLOOR_DIGEST = "b" * 64

  def setup
    @integration = Dev::Deps::ImageIntegration.new(ui: RecordingUi.new, repository: nil, store: nil)
  end

  test "an image installs nothing: the container layer reads the pin" do
    Expect
    !Dev::Deps::ImageIntegration.installs?
  end

  test "lock writes the digest onto every :image pin and leaves other pins alone" do
    Given
    other = Dev::Deps::Dependency.new(name: "rake", integration: :bundler, group: :app, version: "13", hash: nil, metadata: {})

    When
    stamped = @integration.lock(Dev::Deps::Lockfile.new([other, pin, pin(name: "two")])).pins

    Then
    stamped[0].equal?(other)
    stamped[1].metadata["digest"] == Dev::EnvironmentImage.from_pin(pin).digest
    stamped[2].metadata["digest"] == Dev::EnvironmentImage.from_pin(pin(name: "two")).digest
  end

  test "lock re-stamps a pin carrying a stale digest: the re-lock is where staleness is cured, not refused" do
    When
    stamped = @integration.lock(Dev::Deps::Lockfile.new([pin(digest: "f" * 64)])).pins

    Then
    stamped[0].metadata["digest"] == Dev::EnvironmentImage.from_pin(pin).digest
  end

  test "lock records the platform read from the floor: #{why} (dev#876)" do
    When "the resolver's pin: the floor's platforms, no platform recorded yet"
    stamped = @integration.lock(Dev::Deps::Lockfile.new([pin(platform: nil, platforms: published)])).pins

    Then "the lock says which platform the image is, and keeps what the floor publishes beside it"
    stamped[0].metadata["platform"] == resolved
    stamped[0].metadata["platforms"] == published

    Where
    why                                     | published                      | resolved
    "the one platform of a lone manifest"   | ["linux/arm64/v8"]             | "linux/arm64/v8"
    "dev's Linux platform out of a list"    | ["linux/arm64", "linux/amd64"] | "linux/amd64"
  end

  test "lock re-reads the platform from the floor, replacing what a pin recorded — a lock written under the retired `platform` line relocks to the floor's" do
    When
    stamped = @integration.lock(Dev::Deps::Lockfile.new([pin(platform: "linux/arm64", platforms: ["linux/amd64", "linux/arm64"])])).pins

    Then
    stamped[0].metadata["platform"] == "linux/amd64"
  end

  test "lock refuses a manifest list without dev's Linux platform — the relock names a floor that publishes it" do
    When
    @integration.lock(Dev::Deps::Lockfile.new([pin(platform: nil, platforms: ["linux/arm64", "linux/ppc64le"])]))

    Then
    error = raises(Dev::EnvironmentImage::PlatformError)
    error.message.include?("a floor that publishes linux/amd64")
  end

  private

  def pin(name: "snappy-linux", digest: nil, platform: "linux/amd64", platforms: ["linux/amd64"])
    metadata = {
      "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => platform, "platforms" => platforms,
      "registry" => "ghcr.io/d3mlabs", "apt" => ["dos2unix"],
    }
    metadata["digest"] = digest if digest
    Dev::Deps::Dependency.new(
      name: name, integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{FLOOR_DIGEST}", metadata: metadata,
    )
  end
end
