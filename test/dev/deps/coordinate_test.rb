# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/coordinate"

transform!(RSpock::AST::Transformation)
class Dev::Deps::CoordinateTest < Minitest::Test
  test "every coordinate is a value: equal by members, usable as a key" do
    Expect
    a == b
    { a => 1 }.key?(b)
    a != other

    Where
    a | b | other
    Dev::Deps::TapName.new(name: "d3mlabs/d3mlabs") | Dev::Deps::TapName.new(name: "d3mlabs/d3mlabs") | Dev::Deps::TapName.new(name: "homebrew/core")
    Dev::Deps::RepoSlug.new(slug: "d3mlabs/ai-flow") | Dev::Deps::RepoSlug.new(slug: "d3mlabs/ai-flow") | Dev::Deps::RepoSlug.new(slug: "d3mlabs/dev")
    Dev::Deps::GitRemote.new(url: "https://github.com/fmtlib/fmt") | Dev::Deps::GitRemote.new(url: "https://github.com/fmtlib/fmt") | Dev::Deps::GitRemote.new(url: "https://github.com/fork/fmt")
    Dev::Deps::Url.new(url: "https://example.com/a.tar.gz") | Dev::Deps::Url.new(url: "https://example.com/a.tar.gz") | Dev::Deps::Url.new(url: "https://example.com/b.tar.gz")
    Dev::Deps::ImageRef.new(host: "ghcr.io", repository: "d3mlabs/x", tag: "1") | Dev::Deps::ImageRef.new(host: "ghcr.io", repository: "d3mlabs/x", tag: "1") | Dev::Deps::ImageRef.new(host: "ghcr.io", repository: "d3mlabs/x", tag: "2")
    Dev::Deps::SteamBranch.new(app: "1690800") | Dev::Deps::SteamBranch.new(app: "1690800", branch: "public") | Dev::Deps::SteamBranch.new(app: "1690800", branch: "experimental")
  end

  test "two kinds of coordinate spelled alike are not equal: the kind is part of the value" do
    Expect
    Dev::Deps::RepoSlug.new(slug: "d3mlabs/d3mlabs") != Dev::Deps::TapName.new(name: "d3mlabs/d3mlabs")
    Dev::Deps::GitRemote.new(url: "https://example.com/x") != Dev::Deps::Url.new(url: "https://example.com/x")
  end

  test "the default Steam branch is public" do
    Expect
    Dev::Deps::SteamBranch.new(app: "1690800").branch == "public"
  end

  test "an image reference's path is its host and repository, the floor the lock records as from" do
    Expect
    Dev::Deps::ImageRef.new(host: "ghcr.io", repository: "d3mlabs/x", tag: "1").path == "ghcr.io/d3mlabs/x"
  end

  test "ImageRef.parse reads <registry>/<repository>:<tag> as written in an image's from:" do
    Expect
    Dev::Deps::ImageRef.parse("ghcr.io/d3mlabs/unreal-engine-build-base:ue5.8-3") ==
      Dev::Deps::ImageRef.new(host: "ghcr.io", repository: "d3mlabs/unreal-engine-build-base", tag: "ue5.8-3")
    Dev::Deps::ImageRef.parse("localhost:5000/team/img:v1") ==
      Dev::Deps::ImageRef.new(host: "localhost:5000", repository: "team/img", tag: "v1")
  end

  test "#{written.inspect} is not an image reference" do
    When
    Dev::Deps::ImageRef.parse(written)

    Then
    raises Dev::Deps::ImageRef::FormatError

    Where
    written
    ""
    "ubuntu:22.04"
    "ghcr.io/d3mlabs/x"
    "ghcr.io/d3mlabs/x@sha256:abcd"
    "ghcr.io/d3mlabs/x:"
  end
end
