# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/platform"

transform!(RSpock::AST::Transformation)
class Dev::PlatformTest < Minitest::Test
  include SorbetHelper

  test "key names the OS and a normalized architecture: #{ruby_platform} / #{host_cpu} -> #{expected}" do
    Expect "one spelling per OS/arch pair, whatever the toolchain calls them"
    Dev::Platform.key(ruby_platform:, host_cpu:) == expected

    Where
    ruby_platform          | host_cpu  | expected
    "x86_64-linux"         | "x86_64"  | "linux-x86_64"
    "x86_64-linux-musl"    | "x86_64"  | "linux-x86_64"
    "aarch64-linux"        | "aarch64" | "linux-arm64"
    "arm64-darwin24"       | "arm64"   | "darwin-arm64"
    "x86_64-darwin23"      | "x86_64"  | "darwin-x86_64"
    "x64-mingw-ucrt"       | "x64"     | "windows-x86_64"
  end

  test "from_docker maps a docker platform onto the same key: #{docker} -> #{expected}" do
    Expect "docker's arch spellings land on dev's"
    Dev::Platform.from_docker(docker) == expected

    Where
    docker          | expected
    "linux/amd64"   | "linux-x86_64"
    "linux/arm64"   | "linux-arm64"
    "linux/x86_64"  | "linux-x86_64"
    "darwin/arm64"  | "darwin-arm64"
  end

  test "os is the key's first half on its own: #{ruby_platform} -> #{expected}" do
    Expect
    Dev::Platform.os(ruby_platform:) == expected

    Where
    ruby_platform       | expected
    "x86_64-linux"      | "linux"
    "arm64-darwin24"    | "darwin"
    "x64-mingw-ucrt"    | "windows"
  end

  test "parts splits a key back into the halves key joined: #{key} -> #{expected}" do
    Expect
    Dev::Platform.parts(key) == expected

    Where
    key              | expected
    "linux-x86_64"   | ["linux", "x86_64"]
    "darwin-arm64"   | ["darwin", "arm64"]
    "windows-x86_64" | ["windows", "x86_64"]
  end

  test "OSES and ARCH_NAMES are the spellings a key is made of" do
    Expect "every key composes from them"
    Dev::Platform::OSES == ["darwin", "linux", "windows"]
    Dev::Platform::ARCH_NAMES == ["x86_64", "arm64"]
    Dev::Platform.parts(Dev::Platform.key(ruby_platform: "aarch64-linux", host_cpu: "aarch64")) ==
      [Dev::Platform::OSES[1], Dev::Platform::ARCH_NAMES[1]]
  end

  test "current describes this process's platform" do
    Expect "an os-arch pair"
    Dev::Platform.current.match?(/\A(darwin|linux|windows)-(x86_64|arm64)\z/)
  end
end
