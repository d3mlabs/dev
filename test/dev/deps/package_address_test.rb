# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/package_address"
require "dev/deps/package_id"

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
end
