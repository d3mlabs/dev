# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/environment_image"
require "dev/deps/dependency"
require "digest"

transform!(RSpock::AST::Transformation)
class Dev::EnvironmentImageTest < Minitest::Test
  FLOOR_DIGEST = "a" * 64

  test "the generated Dockerfile is the floor by digest, the apt layer, dev's contract, and the marker from a build arg" do
    Given "a locked image pin"
    image = Dev::EnvironmentImage.from_pin(pin(apt: ["winbind", "dos2unix"]))

    Expect "exactly this text — the digest is computed over it, so it is the contract"
    image.dockerfile == expected_dockerfile
  end

  test "an image with no apt lines is the floor plus dev's contract: no apt layer at all" do
    Expect
    !Dev::EnvironmentImage.from_pin(pin(apt: [])).dockerfile.include?("apt-get")
  end

  test "digest is the SHA-256 of the Dockerfile text; tag, marker and build arg all carry it" do
    Given
    image = Dev::EnvironmentImage.from_pin(pin)

    Expect "one spelling of the identity everywhere"
    image.digest == Digest::SHA256.hexdigest(image.dockerfile)
    image.digest.match?(/\A[0-9a-f]{64}\z/)
    image.tag == image.digest
    image.repository == "ghcr.io/d3mlabs/snappy-linux"
    image.ref == "#{image.repository}:#{image.digest}"
    image.build_args == { "DEV_ENVIRONMENT_DIGEST" => image.digest }
    image.marker == "name=snappy-linux\ndigest=#{image.digest}\n"
    image.short_digest == image.digest[0, 12]
  end

  test "the digest changes with every input: #{what}" do
    Given
    base = Dev::EnvironmentImage.from_pin(pin)

    Expect
    Dev::EnvironmentImage.from_pin(pin(**change)).digest != base.digest

    Where
    what                 | change
    "the floor's digest" | { from_digest: "b" * 64 }
    "the floor's name"   | { from: "ghcr.io/d3mlabs/other-floor" }
    "the platform"       | { platform: "linux/arm64", platforms: ["linux/amd64", "linux/arm64"] }
    "the apt set"        | { apt: ["libnss3"] }
    "the image's name"   | { name: "other" }
  end

  test "the digest ignores what is not image content: the registry it publishes to, apt order, the container's shape" do
    Given "the same recipe with and without the container's shape"
    shaped = pin(persist: true, volumes: ["/e:/ue"], run_env: { "TOKEN" => "ns/token" })

    Expect "the Dockerfile text — hence the digest — is identical"
    Dev::EnvironmentImage.from_pin(pin(registry: "elsewhere.io/x")).digest == Dev::EnvironmentImage.from_pin(pin).digest
    Dev::EnvironmentImage.from_pin(pin(apt: ["b", "a"])).digest == Dev::EnvironmentImage.from_pin(pin(apt: ["a", "b"])).digest
    Dev::EnvironmentImage.from_pin(shaped).dockerfile == Dev::EnvironmentImage.from_pin(pin).dockerfile
    Dev::EnvironmentImage.from_pin(shaped).digest == Dev::EnvironmentImage.from_pin(pin).digest
  end

  test "persist, volumes and run_env are read off the pin — the container's shape, absent by default (dev#307)" do
    Given
    bare = Dev::EnvironmentImage.from_pin(pin)
    shaped = Dev::EnvironmentImage.from_pin(pin(persist: true, volumes: ["/e:/ue"], run_env: { "TOKEN" => "ns/token" }))

    Expect
    bare.persist == false
    bare.volumes == []
    bare.run_env == {}
    shaped.persist == true
    shaped.volumes == ["/e:/ue"]
    shaped.run_env == { "TOKEN" => "ns/token" }
  end

  test "executes? is the image's own OS and nothing the project cross-builds in it: a Linux image runs linux64 binaries only (dev#754)" do
    Given
    linux = Dev::EnvironmentImage.from_pin(pin)

    Expect
    !linux.executes?(Dev::Lifecycle::Platform::Win64)
    linux.executes?(Dev::Lifecycle::Platform::Linux64)
    !linux.executes?(Dev::Lifecycle::Platform::Macos)
  end

  test "a lock written before target_platforms retired still reads: the key is ignored and never enters the digest (dev#876)" do
    Given
    old = pin(extra: { "target_platforms" => ["win64", "linux64"] })

    Expect
    Dev::EnvironmentImage.from_pin(old).digest == Dev::EnvironmentImage.from_pin(pin).digest
  end

  test "the platform is read from the floor when the lock has not recorded one: #{why} (dev#876)" do
    Expect
    Dev::EnvironmentImage.from_pin(pin(platform: nil, platforms: published)).platform == resolved

    Where
    why                                                     | published                                        | resolved
    "a single-platform floor is its one platform"           | ["linux/arm64/v8"]                               | "linux/arm64/v8"
    "a manifest list resolves to dev's Linux platform"      | ["linux/arm64", "linux/amd64"]                   | "linux/amd64"
    "whatever else the list carries beside it"              | ["linux/amd64", "linux/arm64/v8", "windows/amd64"] | "linux/amd64"
  end

  test "a manifest list without dev's Linux platform is a PlatformError naming a floor that publishes it — nothing in the block picks one" do
    When
    Dev::EnvironmentImage.from_pin(pin(platform: nil, platforms: ["linux/arm64", "linux/ppc64le"]))

    Then
    error = raises(Dev::EnvironmentImage::PlatformError)
    error.message.include?("the floor publishes 2 platforms (linux/arm64, linux/ppc64le), none of them linux/amd64")
    error.message.include?("a floor that publishes linux/amd64")
    !error.message.include?("`platform")
  end

  test "a platform the lock recorded is read as recorded when the floor still publishes it" do
    Expect
    Dev::EnvironmentImage.from_pin(pin(platform: "linux/arm64", platforms: ["linux/amd64", "linux/arm64"])).platform == "linux/arm64"
  end

  test "a recorded platform the floor no longer publishes is a PlatformError naming the re-lock" do
    When
    Dev::EnvironmentImage.from_pin(pin(platform: "linux/arm64", platforms: ["linux/amd64"]))

    Then
    error = raises(Dev::EnvironmentImage::PlatformError)
    error.message.include?("the lock records platform linux/arm64, which the floor does not publish (linux/amd64)")
    error.message.include?("dev deps update")
  end

  test "dev_platform is the platform as dev's key, variant dropped" do
    Expect
    Dev::EnvironmentImage.from_pin(pin).dev_platform == "linux-x86_64"
    Dev::EnvironmentImage.from_pin(pin(platform: "linux/arm64/v8", platforms: ["linux/arm64/v8"])).dev_platform == "linux-arm64"
  end

  test "floor_ref is the floor pinned by digest — what the FROM line pulls" do
    Expect
    Dev::EnvironmentImage.from_pin(pin).floor_ref == "ghcr.io/d3mlabs/unreal-engine-build-base@sha256:#{FLOOR_DIGEST}"
  end

  test "from_pin accepts a pin whose stored digest is what this dev computes" do
    Given
    current = Dev::EnvironmentImage.from_pin(pin)

    Expect
    Dev::EnvironmentImage.from_pin(pin(digest: current.digest)).digest == current.digest
  end

  test "from_pin refuses a pin locked by another dev as stale, naming the re-lock" do
    When "the lock carries a digest this dev's template would not produce"
    Dev::EnvironmentImage.from_pin(pin(digest: "f" * 64))

    Then
    error = raises(Dev::EnvironmentImage::StaleDigestError)
    error.message.include?("dev deps update")
  end

  test "with_lock_facts stamps the pin's metadata with the computed digest and the resolved platform, the lock's copy to check against" do
    Given "a pin not yet stamped, over a manifest list"
    dep = pin(platform: nil, platforms: ["linux/arm64", "linux/amd64"])
    image = Dev::EnvironmentImage.from_pin(dep)

    When
    stamped = image.with_lock_facts(dep)

    Then
    stamped.metadata["digest"] == image.digest
    stamped.metadata["platform"] == "linux/amd64"
    stamped.metadata.except("digest", "platform") == dep.metadata.except("platform")
  end

  private

  # Built from lines, not a heredoc: the test transformer cannot round-trip
  # an interpolated heredoc with escapes.
  def expected_dockerfile
    [
      "FROM --platform=linux/amd64 ghcr.io/d3mlabs/unreal-engine-build-base@sha256:" + FLOOR_DIGEST,
      "USER root",
      "ENV DEBIAN_FRONTEND=noninteractive",
      'RUN apt-get -y update \\',
      '    && apt-get -y install --no-install-recommends dos2unix winbind \\',
      '    && apt-get clean \\',
      '    && rm -rf /var/lib/apt/lists/*',
      'ENV PATH="/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin:$PATH"',
      "ARG DEV_ENVIRONMENT_DIGEST",
      'RUN install -d /etc/dev \\',
      %q(    && printf 'name=%s\ndigest=%s\n' snappy-linux "$DEV_ENVIRONMENT_DIGEST" > /etc/dev/environment),
      "USER builder",
    ].join("\n") + "\n"
  end

  def pin(name: "snappy-linux", from: "ghcr.io/d3mlabs/unreal-engine-build-base", from_digest: FLOOR_DIGEST,
    platform: "linux/amd64", platforms: ["linux/amd64"], registry: "ghcr.io/d3mlabs", apt: ["dos2unix"], digest: nil,
    persist: nil, volumes: nil, run_env: nil, extra: {})
    metadata = { "from" => from, "platform" => platform, "platforms" => platforms, "registry" => registry, "apt" => apt }.merge(extra)
    metadata["digest"] = digest if digest
    metadata["persist"] = persist unless persist.nil?
    metadata["volumes"] = volumes if volumes
    metadata["run_env"] = run_env if run_env
    Dev::Deps::Dependency.new(
      name: name, integration: :image, group: :app, version: "ue5.8-3", hash: "SHA256=#{from_digest}", metadata: metadata,
    )
  end
end
