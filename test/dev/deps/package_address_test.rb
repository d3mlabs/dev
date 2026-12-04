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

    Expect "the axes are readable and source defaults to nil"
    id.integration == :bundler
    id.name == "ffi"
    id.source.nil?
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

  test "source-based addresses carry their source coordinates" do
    Given "a git-backed cmake dependency"
    id = Dev::Deps::PackageAddress.new(integration: :cmake, name: "boost",
      source: "https://github.com/boostorg/boost.git")

    Expect "the coordinate participates in the address, not in the identity"
    id.source == "https://github.com/boostorg/boost.git"
    id != Dev::Deps::PackageAddress.new(integration: :cmake, name: "boost")
    id.id == Dev::Deps::PackageAddress.new(integration: :cmake, name: "boost").id
  end

  test "renders integration/name for registry addresses" do
    Given "a registry-backed address"
    id = Dev::Deps::PackageAddress.new(integration: :brew, name: "cmake")

    Expect
    id.to_s == "brew/cmake"
  end

  test "renders the source alongside for source-based addresses" do
    Given "a source-based address"
    id = Dev::Deps::PackageAddress.new(integration: :cmake, name: "boost",
      source: "https://github.com/boostorg/boost.git")

    Expect
    id.to_s == "cmake/boost (https://github.com/boostorg/boost.git)"
  end

  test "id is the identity the address names: the package in its universe, wherever it is read from" do
    Expect
    Dev::Deps::PackageAddress.new(integration: :gh, name: "ai-flow", source: "d3mlabs/ai-flow").id ==
      Dev::Deps::PackageId.new(integration: :gh, name: "ai-flow")
  end
end
