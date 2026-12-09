# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps"

transform!(RSpock::AST::Transformation)
class Dev::Deps::ImageDSLTest < Minitest::Test
  FLOOR = "ghcr.io/d3mlabs/unreal-engine-build-base:ue5.8-3"

  test "image declares the floor as an :image dependency with the OS layer as its materialization" do
    When "declaring an image block"
    config = Dev::Deps.define do
      image "snappy-linux", from: FLOOR do
        platform "linux/amd64"
        apt "winbind", "dos2unix"
        apt "lib32stdc++6", "dos2unix"
      end
    end

    Then "one declaration: the floor is the coordinate, the block's lines the materialization, sorted and unique"
    decls = config.declarations
    decls.size == 1
    decl = decls[0]
    decl.name == "snappy-linux"
    decl.integration == :image
    decl.coordinate == Dev::Deps::ImageRef.parse(FLOOR)
    decl.requirement.any?
    decl.options == {}
    decl.scope.group == Dev::Deps::Scope::ROOT_GROUP
    decl.materialization == {
      "platform" => "linux/amd64",
      "apt" => ["dos2unix", "lib32stdc++6", "winbind"],
      "registry" => "ghcr.io/d3mlabs",
    }

    config.exports.empty? # never exported: an integration's manifest cannot declare a project's environment
  end

  test "registry defaults to the floor's — the image publishes beside what it derives from — and is overridable" do
    When
    config = Dev::Deps.define do
      image "a", from: FLOOR
      image "b", from: FLOOR, registry: "registry.example.com/team"
    end

    Then
    config.declarations.map { |d| d.materialization["registry"] } == ["ghcr.io/d3mlabs", "registry.example.com/team"]
  end

  test "a block without platform or apt is the floor alone: nil platform, no packages" do
    When
    config = Dev::Deps.define { image "bare", from: FLOOR }

    Then
    config.declarations[0].materialization == { "platform" => nil, "apt" => [], "registry" => "ghcr.io/d3mlabs" }
  end

  test "persist, volume and run_env shape the image's container and ride the materialization (dev#307)" do
    When "declaring the container's shape inside the block"
    config = Dev::Deps.define do
      image "snappy-linux", from: FLOOR do
        persist true
        volume "~/.dev/engines/unreal-engine-css:/ue"
        volume "~/.dev/wwise:/var/cache/dev/wwise-cli:ro"
        run_env "STAGING_DEPLOY_KEY" => "staging/deploy_key"
        run_env "WWISE_TOKEN" => "wwise/token"
      end
    end

    Then "each verb accumulates, as written"
    materialization = config.declarations[0].materialization
    materialization["persist"] == true
    materialization["volumes"] == ["~/.dev/engines/unreal-engine-css:/ue", "~/.dev/wwise:/var/cache/dev/wwise-cli:ro"]
    materialization["run_env"] == { "STAGING_DEPLOY_KEY" => "staging/deploy_key", "WWISE_TOKEN" => "wwise/token" }
  end

  test "a block declaring none of the container's shape carries none of its keys: the lock says nothing it was not told" do
    When
    config = Dev::Deps.define do
      image "x", from: FLOOR do
        persist false
      end
    end

    Then
    materialization = config.declarations[0].materialization
    !materialization.key?("persist")
    !materialization.key?("volumes")
    !materialization.key?("run_env")
  end

  test "target_platforms declares what the image's toolchain emits and rides the materialization beside apt (dev#192)" do
    When "declaring the capability, repeatably, in any order and spelling"
    config = Dev::Deps.define do
      image "cellbound-3d-linux", from: FLOOR do
        platform "linux/amd64"
        target_platforms :linux64
        target_platforms :win64, "linux64"
        apt "winbind"
      end
    end

    Then "the ids in the platform set's own order, unique, between apt and registry"
    config.declarations[0].materialization == {
      "platform" => "linux/amd64",
      "apt" => ["winbind"],
      "target_platforms" => ["win64", "linux64"],
      "registry" => "ghcr.io/d3mlabs",
    }
  end

  test "a block declaring no target_platforms carries no key: an image that says nothing produces nothing" do
    When
    config = Dev::Deps.define { image "x", from: FLOOR }

    Then
    !config.declarations[0].materialization.key?("target_platforms")
  end

  test "a target_platforms id outside dev's set is a load error listing the set: #{id.inspect}" do
    When
    Dev::Deps.define do
      image "x", from: FLOOR do
        target_platforms id
      end
    end

    Then
    error = raises(Dev::Deps::ImageDSL::UnknownTargetPlatformError)
    error.message.include?("target_platforms")
    error.message.include?("win64, linux64, macos")

    Where
    id
    :Win64
    "linux/amd64"
    :ps5
  end

  test "several blocks declare several images: the design assumes none is the only one" do
    When
    config = Dev::Deps.define do
      image "linux", from: FLOOR
      image "linux-gpu", from: FLOOR do
        apt "libvulkan1"
      end
    end

    Then
    config.declarations.map(&:name) == ["linux", "linux-gpu"]
  end

  test "apt outside an image block is a load error that says where it belongs: #{where}" do
    When
    Dev::Deps.define(&block)

    Then
    error = raises(Dev::Deps::GroupDSL::AptOutsideImageError)
    error.message.include?("image")

    Where
    where        | block
    "top level"  | proc { apt "winbind" }
    "in a group" | proc { group(:build) { apt "winbind" } }
  end

  test "a store verb inside an image block declares a row the image's environment holds (dev#875): #{verb}" do
    When
    config = Dev::Deps.define do
      image "x", from: FLOOR do
        send(verb, *args, **kwargs)
      end
    end

    Then "the row is in the root group, placed in the image; the image's own pin is universal"
    row = config.declarations.find { |decl| decl.integration != :image }
    row.scope.group == Dev::Deps::Scope::ROOT_GROUP
    row.scope.environment == Dev::Deps::Environment::Image.new(name: "x")
    config.declarations.find { |decl| decl.integration == :image }.scope.environment.nil?

    Where
    verb      | args                | kwargs
    :gh       | ["UnrealEngine"]    | { github: "d3mlabs/x", tag: "v1", assets: "a-*.zip" }
    :brew     | ["cmake"]           | {}
    :gem      | ["rake"]            | {}
    :pip      | ["numpy"]           | {}
    :cmake    | ["boost"]           | { url: "https://e.com/b.tgz" }
    :steam    | ["server"]          | { app: 1 }
    :ficsit   | ["SML"]             | {}
    :luarocks | ["luaunit"]         | {}
    :xcode    | ["16.0"]            | {}
    :wwise    | ["wwise"]           | { sdk: "1", integration: "2", ue: "5.8" }
    :custom   | ["x"]               | { integration: :foo }
  end

  test "an apt package name that is not a Debian package name is a load error: #{name.inspect}" do
    When
    Dev::Deps.define do
      image "x", from: FLOOR do
        apt name
      end
    end

    Then
    raises Dev::Deps::ImageDSL::InvalidPackageNameError

    Where
    name            | _
    "libnss3=2:3.1" | "a version: a distro package cannot be pinned, the image is the pin"
    "Winbind"       | "upper case"
    ""              | "empty"
    "a b"           | "a space"
  end

  test "an image named host is a load error: the name is dev.yml's `environment: host`, the placement that is no image" do
    When
    Dev::Deps.define { image "host", from: FLOOR }

    Then
    error = raises(Dev::Deps::DSL::ReservedImageNameError)
    error.message.include?("environment: host")
  end

  test "a from: that is not <registry>/<repository>:<tag> is refused at the row: #{why}" do
    When
    Dev::Deps.define { image "x", from: written }

    Then
    raises Dev::Deps::ImageRef::FormatError

    Where
    why                                                        | written
    "no registry host: the floor is never a floating Hub name" | "ubuntu:22.04"
    "no tag: nothing to resolve"                               | "ghcr.io/d3mlabs/unreal-engine-build-base"
    "a digest is already resolved; declare the tag"            | "ghcr.io/d3mlabs/unreal-engine-build-base@sha256:abc"
  end

  test "image without from: is an ArgumentError: the floor is not optional" do
    When
    Dev::Deps.define { image "x" }

    Then
    raises ArgumentError
  end

  test "image inside a group is not a verb there: the environment is the project's, not a group's" do
    When
    Dev::Deps.define { group(:build) { image "x", from: FLOOR } }

    Then
    raises NoMethodError
  end
end
