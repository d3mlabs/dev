# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle/workflow_marker"
require "support/value_semantics_assertions"

# The first line of a carried workflow: the package, the version it was
# rendered from and the command that refreshes it, written and read back
# by one grammar.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::WorkflowMarkerTest < Minitest::Test
  include ValueSemanticsAssertions

  MARKER = Dev::Lifecycle::WorkflowMarker

  test "the line names the package, the version and the refreshing command, and parses back to the same marker" do
    Given
    marker = MARKER.new(package: "ai-flow", version: "1.2.14", refresh: "dev deps update")

    Expect
    marker.line == "# carried from ai-flow 1.2.14 — do not hand-edit; run `dev deps update` to refresh"
    MARKER.parse(marker.line) == marker
  end

  test "a line that is not the marker parses to nothing: #{what}" do
    Expect
    MARKER.parse(line).nil?

    Where
    what                                  | line
    "a repo's own comment"                | "# The lifecycle workflow stub dev ships"
    "a yaml key"                          | "name: dev plan"
    "the marker with its version missing" | "# carried from dev — do not hand-edit; run `dev up` to refresh"
    "the legacy line"                     | "# mirrored from dev share/workflows/dev-plan.yml — do not hand-edit; run `dev plan init` to update"
    "an empty line"                       | ""
  end

  test "the legacy line is recognized by its own pattern, the command it names read out; a line of another shape is not" do
    Given
    legacy = "# mirrored from dev share/workflows/dev-fleet.yml — do not hand-edit; run `dev fleet init` to update"

    Expect
    MARKER::LEGACY_PATTERN.match(legacy)[:refresh] == "dev fleet init"
    MARKER::LEGACY_PACKAGE == "dev"
    MARKER::LEGACY_PATTERN.match("# mirrored from elsewhere — do not hand-edit").nil?
  end

  test "value semantics: the three facts are the identity" do
    Expect
    assert_value_semantics MARKER.new(package: "dev", version: "0.9.56", refresh: "dev plan init"),
      equal_to: MARKER.new(package: "dev", version: "0.9.56", refresh: "dev plan init"),
      unequal_to: [
        MARKER.new(package: "ai-flow", version: "0.9.56", refresh: "dev plan init"),
        MARKER.new(package: "dev", version: "0.9.57", refresh: "dev plan init"),
        MARKER.new(package: "dev", version: "0.9.56", refresh: "dev up"),
      ]
  end
end
