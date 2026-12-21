# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/coverage"
require "dev/lifecycle/file_selection"
require "pathname"

transform!(RSpock::AST::Transformation)
class Dev::Coverage::ReportScopeTest < Minitest::Test
  SCOPE = Dev::Coverage::ReportScope
  DECLARATION = Dev::Coverage::Declaration
  SELECTION = Dev::Lifecycle::FileSelection

  test "the default scope is the report dev test writes, over every path" do
    Given
    scope = SCOPE.default

    Expect
    scope.report == Pathname("coverage/lcov.info")
    scope.covers?(Pathname("lib/dev.rb"))
    scope.covers?(Pathname("src/main.cpp"))
    scope.to_s == "coverage/lcov.info"
  end

  test "a declared scope covers what its patterns select, in the gitignore syntax of files:" do
    Given "a C++ suite's report over src/ and include/, the generated sources taken back out"
    scope = SCOPE.new(report: Pathname("build/lcov.info"), selection: SELECTION.parse(["src/", "include/", "!src/generated/"]))

    Expect
    scope.covers?(Pathname("src/main.cpp"))
    scope.covers?(Pathname("include/x.h"))
    !scope.covers?(Pathname("src/generated/pb.cpp"))
    !scope.covers?(Pathname("lib/dev.rb"))
    scope.to_s == "build/lcov.info (src/ include/ !src/generated/)"
  end

  test "the declaration: DEFAULT is the one default scope, NONE has no scope and says so" do
    Expect
    DECLARATION::DEFAULT.scopes == [SCOPE.default]
    !DECLARATION::DEFAULT.none?
    DECLARATION::NONE.scopes == []
    DECLARATION::NONE.none?
  end

  test "value semantics: a scope is its report and selection; a declaration its scopes" do
    Expect
    assert_value_semantics(
      SCOPE.new(report: Pathname("a.info"), selection: SELECTION.parse(["lib/"])),
      equal_to: SCOPE.new(report: Pathname("a.info"), selection: SELECTION.parse(["lib/"])),
      unequal_to: [SCOPE.new(report: Pathname("b.info"), selection: SELECTION.parse(["lib/"])), SCOPE.default],
    )
    assert_value_semantics(
      DECLARATION.new(scopes: [SCOPE.default]),
      equal_to: DECLARATION::DEFAULT,
      unequal_to: [DECLARATION::NONE],
    )
  end
end
