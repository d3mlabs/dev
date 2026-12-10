# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/declaration"
require "dev/deps/declarations"

transform!(RSpock::AST::Transformation)
class Dev::Deps::DeclarationsTest < Minitest::Test
  def atom(name)
    Dev::Deps::Declaration.new(name: name, integration: :ficsit, requirement: Dev::Deps::Requirement.parse("^1.0"))
  end

  # A published edge: the ask alone, nothing carried.
  def edge(name)
    Dev::Deps::Edge.new(declaration: atom(name))
  end

  test "Resolved carries the declared dependency list" do
    Given "a resolved claim over two declarations"
    resolved = Dev::Deps::Declarations::Resolved.new([atom("SML"), atom("AreaActions")])

    Expect
    resolved.declarations == [atom("SML"), atom("AreaActions")]
  end

  test "Resolved([]) is an affirmative claim of requiring nothing" do
    Given "a resolved claim with no declarations"
    resolved = Dev::Deps::Declarations::Resolved.new([])

    Expect "the list is present and empty — distinct from ToolOwned"
    resolved.declarations == []
    !resolved.is_a?(Dev::Deps::Declarations::ToolOwned)
  end

  test "Resolved is value-equal and hash-stable" do
    Given "two claims built independently from the same declarations"
    a = Dev::Deps::Declarations::Resolved.new([atom("SML")])
    b = Dev::Deps::Declarations::Resolved.new([atom("SML")])

    Expect
    a == b
    { a => 1 }.key?(b)
  end

  test "Resolved claims over different declarations are not equal" do
    Given
    a = Dev::Deps::Declarations::Resolved.new([atom("SML")])
    b = Dev::Deps::Declarations::Resolved.new([atom("AreaActions")])

    Expect
    a != b
  end

  test "Resolved freezes its list and shrugs off caller mutation" do
    Given "a claim built from a mutable array"
    atoms = [atom("SML")]
    resolved = Dev::Deps::Declarations::Resolved.new(atoms)

    When "the caller mutates its own array afterwards"
    atoms << atom("AreaActions")

    Then
    resolved.declarations.frozen?
    resolved.declarations == [atom("SML")]
  end

  test "ToolOwned instances are value-equal and hash-stable" do
    Given "two independently built tool-owned claims"
    a = Dev::Deps::Declarations::ToolOwned.new
    b = Dev::Deps::Declarations::ToolOwned.new

    Expect
    a == b
    { a => 1 }.key?(b)
  end

  test "ToolOwned never equals Resolved, even an empty one" do
    Given
    tool_owned = Dev::Deps::Declarations::ToolOwned.new
    empty = Dev::Deps::Declarations::Resolved.new([])

    Expect
    tool_owned != empty
    empty != tool_owned
  end

  test "Published reads its edges through the reader, each time it is asked — nothing is fetched at construction" do
    Given "a claim whose reader counts its reads"
    reads = 0
    published = Dev::Deps::Declarations::Published.new do
      reads += 1
      [edge("SML")]
    end

    Expect "construction read nothing; a read fetches"
    reads == 0
    published.read == [edge("SML")]
    reads == 1
  end

  test "a published edge carries the pin it was locked at when the upstream wrote one, and nothing otherwise" do
    Given "an edge with the version to mint from, and a bare one"
    carried = Dev::Deps::PackageVersion.carried(version: "1.7.1", digest: nil, source: "homebrew/core@abc", metadata: { "tap" => "homebrew/core" })
    with_pin = Dev::Deps::Edge.new(declaration: atom("jq"), carried:)

    Expect
    with_pin.carried == carried
    edge("jq").carried.nil?
    with_pin != edge("jq")
    with_pin == Dev::Deps::Edge.new(declaration: atom("jq"), carried:)
  end

  test "Published claims are equal through one reader and not through two: what is read is not known until it is" do
    Given
    reader = -> { [edge("SML")] }
    a = Dev::Deps::Declarations::Published.new(&reader)
    b = Dev::Deps::Declarations::Published.new(&reader)
    other = Dev::Deps::Declarations::Published.new { [edge("SML")] }

    Expect
    a == b
    { a => 1 }.key?(b)
    a != other
    a != Dev::Deps::Declarations::Resolved.new([atom("SML")])
  end

  test "variants discriminate by class in a case expression" do
    Given "one claim of each variant"
    claims = [
      Dev::Deps::Declarations::Resolved.new([atom("SML")]),
      Dev::Deps::Declarations::Published.new { [edge("SML")] },
      Dev::Deps::Declarations::ToolOwned.new,
    ]

    When "casing on the variant"
    kinds = claims.map do |claim|
      case claim
      when Dev::Deps::Declarations::Resolved then :resolved
      when Dev::Deps::Declarations::Published then :published
      when Dev::Deps::Declarations::ToolOwned then :tool_owned
      end
    end

    Then
    kinds == [:resolved, :published, :tool_owned]
  end
end
