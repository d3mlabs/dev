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

  private

  def pin(name: "snappy-linux", digest: nil)
    metadata = {
      "from" => "ghcr.io/d3mlabs/unreal-engine-build-base", "platform" => "linux/amd64", "platforms" => ["linux/amd64"],
      "registry" => "ghcr.io/d3mlabs", "apt" => ["dos2unix"],
    }
    metadata["digest"] = digest if digest
    Dev::Deps::Dependency.new(
      name: name, integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{FLOOR_DIGEST}", metadata: metadata,
    )
  end
end
