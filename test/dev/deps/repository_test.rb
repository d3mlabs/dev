# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/repository"
require "dev/deps/dependency"
require "dev/deps/package_address"

transform!(RSpock::AST::Transformation)
class Dev::Deps::RepositoryTest < Minitest::Test
  test "base class find raises NotImplementedError" do
    Given "a base Repository instance"
    repo = Dev::Deps::Repository.new

    When "finding a package"
    repo.find(Dev::Deps::PackageAddress.new(integration: :cmake, name: "boost"))

    Then
    raises NotImplementedError
  end

  test "base class at refuses — no continuous space unless a repository declares one" do
    Given "a base Repository instance"
    repo = Dev::Deps::Repository.new

    When "addressing a revision"
    act = lambda { repo.at(Dev::Deps::PackageAddress.new(integration: :brew, name: "llvm"), "a" * 40) }

    Then "overriding at is the declaration of an addressable space; the base has none"
    error = assert_raises(Dev::Deps::Repository::NoAddressableSpaceError) { act.call }
    error.message.include?("llvm")
  end

  test "base class address_of is the pin's name in its universe: a channel with no source coordinate" do
    Given "a pin of a universe addressed by name alone"
    pin = Dev::Deps::Dependency.new(name: "numpy", integration: :pip, group: :app, version: "2.1.0", hash: nil, metadata: {})

    Expect "the identity find was asked for"
    Dev::Deps::Repository.new.address_of(pin) == Dev::Deps::PackageAddress.new(integration: :pip, name: "numpy")
  end
end
