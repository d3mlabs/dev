# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/running_mounts"
require "support/fake_container_engine"

transform!(RSpock::AST::Transformation)
class Dev::Deps::RunningMountsTest < Minitest::Test
  test "sources maps every running container's mount sources to the container's name, blank lines dropped" do
    Given "an engine whose docker reports two containers with mounts"
    engine = FakeContainerEngine.new(capture_result: lambda { |args|
      case args
      when ["ps", "-q"] then "abc\ndef\n"
      when ["inspect", "--format", Dev::Deps::RunningMounts::INSPECT_FORMAT, "abc", "def"]
        "/dev-snappy-linux\t/mnt/engine\n\n/dev-snappy-linux\t/mnt/cache\n/dev-server\t/mnt/engine\n"
      else ""
      end
    })

    When "reading the mounts"
    sources = Dev::Deps::RunningMounts.new(engine:).sources

    Then "each path names a container mounting it, the leading slash off the name"
    sources == { "/mnt/engine" => "dev-server", "/mnt/cache" => "dev-snappy-linux" }
  end

  test "nothing running, or an engine that does not answer, is no mounts and no inspect" do
    Given "an engine with no containers"
    asked = []
    engine = FakeContainerEngine.new(capture_result: lambda { |args|
      asked << args
      ""
    })

    When
    sources = Dev::Deps::RunningMounts.new(engine:).sources

    Then
    sources == {}
    asked == [["ps", "-q"]]
  end

  test "image_refs is the set of images the running containers run" do
    Given
    engine = FakeContainerEngine.new(capture_result: lambda { |args|
      args == ["ps", "--format", "{{.Image}}"] ? "ghcr.io/a/b:1\nghcr.io/a/b:1\nghcr.io/a/c:2\n" : ""
    })

    Expect
    Dev::Deps::RunningMounts.new(engine:).image_refs == Set.new(["ghcr.io/a/b:1", "ghcr.io/a/c:2"])
  end
end
