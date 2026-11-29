# typed: false
# frozen_string_literal: true

require "test_helper"
require "support/value_semantics_assertions"
require "dev/deps/asset_pattern"

transform!(RSpock::AST::Transformation)
class Dev::Deps::AssetPatternTest < Minitest::Test
  include ValueSemanticsAssertions

  DEPOT = "DepotDownloader-{os}-{arch}.zip"

  test "expand fills {os} and {arch} from the platform through the aliases: #{platform} -> #{expected}" do
    Expect "dev's spelling where the upstream agrees with it, the alias where it does not"
    Dev::Deps::AssetPattern.new(glob: DEPOT, os: { darwin: "macos" }, arch: { x86_64: "x64" })
      .expand(platform:) == expected

    Where
    platform         | expected
    "linux-x86_64"   | "DepotDownloader-linux-x64.zip"
    "linux-arm64"    | "DepotDownloader-linux-arm64.zip"
    "darwin-arm64"   | "DepotDownloader-macos-arm64.zip"
    "darwin-x86_64"  | "DepotDownloader-macos-x64.zip"
    "windows-x86_64" | "DepotDownloader-windows-x64.zip"
  end

  test "a pattern without placeholders is the glob it always was, on every platform" do
    Given "the engine's split tarball glob"
    pattern = Dev::Deps::AssetPattern.new(glob: "UnrealEngine-Wine-Editor-Linux.tar.zst.*")

    Expect "nothing is keyed, nothing is expanded"
    !pattern.platform_keyed?
    pattern.expand(platform: "linux-x86_64") == "UnrealEngine-Wine-Editor-Linux.tar.zst.*"
    pattern.expand(platform: "darwin-arm64") == "UnrealEngine-Wine-Editor-Linux.tar.zst.*"
    pattern.to_lock == { "asset_pattern" => "UnrealEngine-Wine-Editor-Linux.tar.zst.*" }
  end

  test "a placeholder makes the pattern platform-keyed, with or without aliases" do
    Expect
    Dev::Deps::AssetPattern.new(glob: "tool-{os}.tar.gz").platform_keyed?
    Dev::Deps::AssetPattern.new(glob: "tool-{arch}.zip").platform_keyed?
    Dev::Deps::AssetPattern.new(glob: "tool-{os}.tar.gz").expand(platform: "darwin-arm64") == "tool-darwin.tar.gz"
  end

  test "a placeholder may repeat, and a glob's wildcards survive expansion" do
    Expect
    Dev::Deps::AssetPattern.new(glob: "{os}/*-{os}-{arch}-*.zip", os: { linux: "Linux" })
      .expand(platform: "linux-arm64") == "Linux/*-Linux-arm64-*.zip"
  end

  test "to_lock carries the glob and only the alias maps given; from_lock reads them back" do
    Given
    pattern = Dev::Deps::AssetPattern.new(glob: DEPOT, os: { darwin: "macos" }, arch: { x86_64: "x64" })

    Expect "string keys and values, as the lock's YAML spells them"
    pattern.to_lock == {
      "asset_pattern" => DEPOT,
      "asset_os" => { "darwin" => "macos" },
      "asset_arch" => { "x86_64" => "x64" },
    }
    Dev::Deps::AssetPattern.from_lock(pattern.to_lock) == pattern
    Dev::Deps::AssetPattern.new(glob: "tool-{os}.zip", os: { darwin: "mac" }).to_lock ==
      { "asset_pattern" => "tool-{os}.zip", "asset_os" => { "darwin" => "mac" } }
  end

  test "from_lock reads a pin from before placeholders existed, and nil for a source-built pin" do
    Expect
    Dev::Deps::AssetPattern.from_lock({ "repo" => "a/b", "asset_pattern" => "*.tar.zst.*" }) ==
      Dev::Deps::AssetPattern.new(glob: "*.tar.zst.*")
    Dev::Deps::AssetPattern.from_lock({ "repo" => "a/b", "build" => "none" }).nil?
  end

  test "a placeholder naming neither host fact is refused: #{glob}" do
    When
    Dev::Deps::AssetPattern.new(glob:)

    Then "the message names the two the host has"
    error = raises Dev::Deps::AssetPattern::UnknownPlaceholderError
    error.message.include?("{os} and {arch}")
    error.message.include?(unknown)

    Where
    glob                        | unknown
    "tool-{platform}.zip"       | "{platform}"
    "tool-{os}-{cpu}.zip"       | "{cpu}"
    "tool-{}.zip"               | "{}"
  end

  test "an alias map for a placeholder the glob lacks is refused" do
    When
    Dev::Deps::AssetPattern.new(glob: "tool-{os}.zip", arch: { x86_64: "x64" })

    Then
    error = raises Dev::Deps::AssetPattern::AliasWithoutPlaceholderError
    error.message.include?("no {arch}")
  end

  test "an alias keyed on a spelling that is not dev's is refused — the key is dev's, the value the upstream's" do
    When "the map written the wrong way round"
    Dev::Deps::AssetPattern.new(glob: DEPOT, os: { macos: "darwin" })

    Then
    error = raises Dev::Deps::AssetPattern::UnknownPlatformSpellingError
    error.message.include?('"macos"')
    error.message.include?("darwin, linux, windows")
  end

  test "an arch alias keyed on a spelling that is not dev's is refused the same way" do
    When
    Dev::Deps::AssetPattern.new(glob: DEPOT, arch: { amd64: "x64" })

    Then
    error = raises Dev::Deps::AssetPattern::UnknownPlatformSpellingError
    error.message.include?("x86_64, arm64")
  end

  test "a pattern is a value: the glob and its alias maps" do
    Expect
    assert_value_semantics Dev::Deps::AssetPattern.new(glob: DEPOT, os: { darwin: "macos" }),
      equal_to: Dev::Deps::AssetPattern.new(glob: DEPOT, os: { "darwin" => "macos" }),
      unequal_to: [
        Dev::Deps::AssetPattern.new(glob: DEPOT),
        Dev::Deps::AssetPattern.new(glob: DEPOT, os: { darwin: "osx" }),
      ]
    Dev::Deps::AssetPattern.new(glob: DEPOT).frozen?
    Dev::Deps::AssetPattern.new(glob: DEPOT).to_s == DEPOT
  end
end
