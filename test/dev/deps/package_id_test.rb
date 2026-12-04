# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/package_id"

transform!(RSpock::AST::Transformation)
class Dev::Deps::PackageIdTest < Minitest::Test
  test "identifies a package by integration and name, and nothing else" do
    Given
    id = Dev::Deps::PackageId.new(integration: :bundler, name: "ffi")

    Expect
    id.integration == :bundler
    id.name == "ffi"
    id.to_s == "bundler/ffi"
  end

  test "is value-equal, so it works as a key: the lock's, the resolver's, the merge's" do
    Given "two ids built independently"
    a = Dev::Deps::PackageId.new(integration: :bundler, name: "ffi")
    b = Dev::Deps::PackageId.new(integration: :bundler, name: "ffi")

    Expect "they are equal and collapse to one hash key"
    a == b
    { a => 1 }.key?(b)
  end

  test "the same name under different integrations is a different identity" do
    Expect
    Dev::Deps::PackageId.new(integration: :bundler, name: "ffi") != Dev::Deps::PackageId.new(integration: :pip, name: "ffi")
  end
end
