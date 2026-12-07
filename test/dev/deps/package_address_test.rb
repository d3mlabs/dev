# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/package_address"
require "dev/deps/package_id"
require "json"

transform!(RSpock::AST::Transformation)
class Dev::Deps::PackageAddressTest < Minitest::Test
  test "addresses a package by integration and name, at no coordinate for a registry-backed one" do
    Given "an address for a registry-backed package"
    id = Dev::Deps::PackageAddress.new(integration: :bundler, name: "ffi")

    Expect "the axes are readable and the coordinate defaults to nil"
    id.integration == :bundler
    id.name == "ffi"
    id.coordinate.nil?
  end

  test "is value-equal" do
    Given "two addresses built independently from the same coordinates"
    a = Dev::Deps::PackageAddress.new(integration: :bundler, name: "ffi")
    b = Dev::Deps::PackageAddress.new(integration: :bundler, name: "ffi")

    Expect "they are equal and collapse to one hash key"
    a == b
    { a => 1 }.key?(b)
  end

  test "the same name under different integrations is a different address" do
    Given "'ffi' in the bundler universe and in the pip universe"
    gem_id = Dev::Deps::PackageAddress.new(integration: :bundler, name: "ffi")
    pip_id = Dev::Deps::PackageAddress.new(integration: :pip, name: "ffi")

    Expect "they do not collide"
    gem_id != pip_id
  end

  test "addresses carry the coordinate their declaration named" do
    Given "a git-backed cmake dependency"
    remote = Dev::Deps::GitRemote.new(url: "https://github.com/boostorg/boost.git")
    id = Dev::Deps::PackageAddress.new(integration: :cmake, name: "boost", coordinate: remote)

    Expect "the coordinate participates in the address, not in the identity"
    id.coordinate == remote
    id != Dev::Deps::PackageAddress.new(integration: :cmake, name: "boost")
    id.id == Dev::Deps::PackageAddress.new(integration: :cmake, name: "boost").id
  end

  test "id is the identity the address names: the package in its universe, wherever it is read from" do
    Expect
    Dev::Deps::PackageAddress.new(integration: :gh, name: "ai-flow", coordinate: Dev::Deps::RepoSlug.new(slug: "d3mlabs/ai-flow")).id ==
      Dev::Deps::PackageId.new(integration: :gh, name: "ai-flow")
  end

  test "the wire form round-trips an address, its coordinate keyed by kind: #{kind}" do
    Given
    address = Dev::Deps::PackageAddress.new(integration:, name: "pkg", coordinate:)

    When
    written = address.to_json_hash
    read = Dev::Deps::PackageAddress.from_json_hash(JSON.parse(JSON.generate(written)))

    Then
    written == { "integration" => integration.to_s, "name" => "pkg" }.merge(coordinate.nil? ? {} : { "coordinate" => wire })
    read == address

    Where
    kind     | integration | coordinate                                                                       | wire
    "none"   | :bundler    | nil                                                                              | nil
    "a tap"  | :brew       | Dev::Deps::TapName.new(name: "d3mlabs/d3mlabs")                                  | { "tap" => "d3mlabs/d3mlabs" }
    "a repo" | :gh         | Dev::Deps::RepoSlug.new(slug: "d3mlabs/ai-flow")                                 | { "repo" => "d3mlabs/ai-flow" }
    "a git"  | :cmake      | Dev::Deps::GitRemote.new(url: "https://github.com/boostorg/boost.git")           | { "git" => "https://github.com/boostorg/boost.git" }
    "a url"  | :url        | Dev::Deps::Url.new(url: "https://example.com/tool.tar.gz")                       | { "url" => "https://example.com/tool.tar.gz" }
    "an image" | :image    | Dev::Deps::ImageRef.new(host: "ghcr.io", repository: "d3mlabs/base", tag: "ue5") | { "image" => "ghcr.io/d3mlabs/base:ue5" }
    "a steam branch" | :steam | Dev::Deps::SteamBranch.new(app: "1690800", branch: "experimental")            | { "steam" => { "app" => "1690800", "branch" => "experimental" } }
  end

  test "a written coordinate of no kind is refused — #{what}" do
    When
    Dev::Deps::PackageAddress.from_json_hash({ "integration" => "gh", "name" => "pkg", "coordinate" => coordinate })

    Then
    error = raises(Dev::Deps::PackageAddress::UnknownCoordinateFormError)
    error.message.include?(said)

    Where
    what                 | coordinate                                   | said
    "not an object"      | "d3mlabs/ai-flow"                            | "expected an object keyed by its kind"
    "an unknown key"     | { "slug" => "d3mlabs/ai-flow" }              | "expected one key of tap, repo, git, url, image, steam"
    "two keys"           | { "repo" => "a/b", "tap" => "c/d" }          | "expected one key of tap, repo, git, url, image, steam"
    "an image of no tag" | { "image" => "ghcr.io/d3mlabs/base" }        | "is not a floor reference"
  end
end
