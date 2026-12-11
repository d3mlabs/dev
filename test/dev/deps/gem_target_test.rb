# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/gem_target"
require "dev/lifecycle/file_selection"
require "dev/lifecycle/packager_spec"
require "dev/lifecycle/target_declaration"

transform!(RSpock::AST::Transformation)
class Dev::Deps::GemTargetTest < Minitest::Test
  SPEC = Dev::Lifecycle::PackagerSpec
  FILES = Dev::Lifecycle::FileSelection
  DECL = Dev::Lifecycle::TargetDeclaration

  test "a target packaged as a rubygem is a gem target: the declaration's name is the Gemfile group, its desc the summary, the groups its closure's" do
    Given
    declaration = DECL.new(
      name: "ast-transform", desc: "The AST transform",
      packager: SPEC::Rubygem.new(name: "ast_transform", root: "gems/ast_transform", files: FILES.parse(["lib"])),
      deps: [:runtime],
    )

    When
    gem = Dev::Deps::GemTarget.of(declaration, groups: [:runtime, :tooling])

    Then
    gem == Dev::Deps::GemTarget.new(
      spec: SPEC::Rubygem.new(name: "ast_transform", root: "gems/ast_transform", files: FILES.parse(["lib"])),
      target: "ast-transform", summary: "The AST transform", groups: [:runtime, :tooling],
    )
    gem.name == "ast_transform"
    gem.root == "gems/ast_transform"
    gem.gemspec == "gems/ast_transform/ast_transform.gemspec"
    gem.files == FILES.parse(["lib"])
  end

  test "a target packaged otherwise is none: #{packager}" do
    When
    gem = Dev::Deps::GemTarget.of(DECL.new(name: "x", packager:), groups: [])

    Then
    gem.nil?

    Where
    packager                   | _
    SPEC::Archive.new          | nil
    SPEC::None.new             | nil
    SPEC::AsIs.new             | nil
  end
end
