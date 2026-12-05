# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/declaration"
require "dev/deps/requirement"

transform!(RSpock::AST::Transformation)
class Dev::Deps::DeclarationTest < Minitest::Test
  Requirement = Dev::Deps::Requirement

  test "states a package under a requirement in dev's language" do
    Given "a declaration with an explicit requirement"
    decl = Dev::Deps::Declaration.new(
      name: "SML", integration: :ficsit, requirement: Requirement.parse("^3.6"),
    )

    Expect "the atom's facts are readable"
    decl.name == "SML"
    decl.integration == :ficsit
    decl.requirement == Requirement::Caret.new(version: "3.6")
  end

  test "no requirement is Any, a present empty form; no options is the empty hash" do
    Given "a declaration asking nothing"
    decl = Dev::Deps::Declaration.new(name: "boost", integration: :cmake)

    Expect "the requirement is Any — never nil"
    decl.requirement.any?
    decl.options == {}
  end

  test "options are the integration's own vocabulary beside the requirement" do
    Given "a gem with bundler options"
    decl = Dev::Deps::Declaration.new(
      name: "rake", integration: :bundler, requirement: Requirement.parse("^13"), options: { "require" => false },
    )

    Expect
    decl.requirement == Requirement.parse("^13")
    decl.options == { "require" => false }
  end

  test "is value-equal and hash-stable" do
    Given "two declarations built independently from the same facts"
    a = Dev::Deps::Declaration.new(name: "ffi", integration: :bundler, requirement: Requirement.parse("^1.17"))
    b = Dev::Deps::Declaration.new(name: "ffi", integration: :bundler, requirement: Requirement.parse("^1.17"))

    Expect "they are equal and collapse to one hash key"
    a == b
    { a => 1 }.key?(b)
  end

  test "the same name under different integrations is a different declaration" do
    Given "'ffi' declared against bundler and against pip"
    gem_decl = Dev::Deps::Declaration.new(name: "ffi", integration: :bundler)
    pip_decl = Dev::Deps::Declaration.new(name: "ffi", integration: :pip)

    Expect
    gem_decl != pip_decl
  end

  test "a different requirement is a different declaration" do
    Given
    a = Dev::Deps::Declaration.new(name: "ffi", integration: :bundler, requirement: Requirement.parse("^1.17"))
    b = Dev::Deps::Declaration.new(name: "ffi", integration: :bundler, requirement: Requirement.parse("^1.16"))

    Expect
    a != b
  end

  test "is frozen, options included" do
    Given "a declaration"
    decl = Dev::Deps::Declaration.new(name: "boost", integration: :cmake, options: { "cmake_namespace" => "Boost" })

    Expect "the value and its options resist mutation"
    decl.frozen?
    decl.options.frozen?
  end

  test "carries a coordinate as an identity field, not a requirement" do
    Given "a git-backed declaration"
    decl = Dev::Deps::Declaration.new(
      name: "fmt", integration: :cmake,
      requirement: Requirement::Exact.new(version: "11.0.2"), coordinate: Dev::Deps::GitRemote.new(url: "https://github.com/fmtlib/fmt"),
    )

    Expect "the coordinate is a field and the requirement is the version ask alone"
    decl.coordinate == Dev::Deps::GitRemote.new(url: "https://github.com/fmtlib/fmt")
    decl.requirement == Requirement::Exact.new(version: "11.0.2")
  end

  test "coordinate defaults to nil for registry-backed packages" do
    Given "a registry-backed declaration"
    decl = Dev::Deps::Declaration.new(name: "ffi", integration: :bundler)

    Expect
    decl.coordinate.nil?
  end

  test "coordinate participates in equality — same name, different universe, different declaration" do
    Given "one name declared against two coordinates"
    a = Dev::Deps::Declaration.new(name: "fmt", integration: :cmake, coordinate: Dev::Deps::GitRemote.new(url: "https://github.com/fmtlib/fmt"))
    b = Dev::Deps::Declaration.new(name: "fmt", integration: :cmake, coordinate: Dev::Deps::GitRemote.new(url: "https://github.com/fork/fmt"))

    Expect
    a != b
    a.hash != b.hash
  end

  test "carries a revision as an address, not a requirement" do
    Given "a declaration pinning an addressable revision"
    decl = Dev::Deps::Declaration.new(
      name: "opencell", integration: :cmake,
      coordinate: Dev::Deps::GitRemote.new(url: "https://github.com/d3mlabs/opencell"),
      revision: "ee3042f8b0279856061f91069a487e4ed6f69475",
    )

    Expect "the revision is a field and the requirement stays Any"
    decl.revision == "ee3042f8b0279856061f91069a487e4ed6f69475"
    decl.requirement.any?
  end

  test "revision defaults to nil — most asks select over a universe" do
    Given "a requirement-shaped declaration"
    decl = Dev::Deps::Declaration.new(
      name: "googletest", integration: :cmake, requirement: Requirement::Exact.new(version: "v1.17.0"),
    )

    Expect
    decl.revision.nil?
  end

  test "revision participates in equality — two addresses are two asks" do
    Given "one name pinned at two revisions"
    a = Dev::Deps::Declaration.new(name: "opencell", integration: :cmake, revision: "a" * 40)
    b = Dev::Deps::Declaration.new(name: "opencell", integration: :cmake, revision: "b" * 40)

    Expect
    a != b
    a.hash != b.hash
  end

  test "a revision alongside a requirement is a contradiction, rejected loudly" do
    When "declaring both an address and a selection"
    act = lambda do
      Dev::Deps::Declaration.new(
        name: "opencell", integration: :cmake,
        requirement: Requirement::Exact.new(version: "v1.0"), revision: "a" * 40,
      )
    end

    Then "the atom refuses: an address forgoes resolution, a requirement asks for it"
    error = assert_raises(Dev::Deps::Declaration::RevisionWithRequirementError) { act.call }
    error.message.include?("opencell")
  end

  test "a revision alongside options is the same contradiction" do
    When
    Dev::Deps::Declaration.new(name: "opencell", integration: :cmake, options: { "tag" => "v1" }, revision: "a" * 40)

    Then
    raises Dev::Deps::Declaration::RevisionWithRequirementError
  end
end
