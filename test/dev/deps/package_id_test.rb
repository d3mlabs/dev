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

  test "writes as <integration>:<name> and parses back — the lock's spelling of a package another pin names" do
    Given
    id = Dev::Deps::PackageId.new(integration: :gh, name: "ai-flow")

    Expect
    id.to_s == "gh:ai-flow"
    Dev::Deps::PackageId.parse("gh:ai-flow") == id
    Dev::Deps::PackageId.parse("bundler:rubocop-d3mlabs:extra") == Dev::Deps::PackageId.new(integration: :bundler, name: "rubocop-d3mlabs:extra")
  end

  test "a spelling without an integration or a name is refused — #{what}" do
    When
    Dev::Deps::PackageId.parse(text)

    Then
    raises(Dev::Deps::PackageId::MalformedIdError)

    Where
    text       | what
    "ai-flow"  | "no integration"
    ":ai-flow" | "an empty integration"
    "gh:"      | "an empty name"
    ""         | "nothing"
  end
end
