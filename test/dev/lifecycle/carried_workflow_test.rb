# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle/carried_workflow"
require "fileutils"
require "pathname"
require "tmpdir"
require "support/recording_ui"
require "support/value_semantics_assertions"

# A workflow file a package ships as a repo carries it: whose the copy is,
# read from its first line, and the write that renders the template under
# the marker — on real files in a temp dir.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::CarriedWorkflowTest < Minitest::Test
  include ValueSemanticsAssertions

  STATE = Dev::Lifecycle::CarriedWorkflow::State
  TEMPLATE = "#\n# The stub.\nname: shipped\n"
  MARKER = "# carried from ai-flow 1.2.14 — do not hand-edit; run `dev deps update` to refresh"
  RENDERED = "#{MARKER}\n#{TEMPLATE}".freeze
  LEGACY = "# mirrored from dev share/workflows/dev-plan.yml — do not hand-edit; run `dev plan init` to update"

  def setup
    @root = Pathname(Dir.mktmpdir("carried-workflow-"))
    @carried = Dev::Lifecycle::CarriedWorkflow.new(
      path: @root / "nested" / "ai-commands.yml", template: TEMPLATE, package: "ai-flow", version: "1.2.14",
    )
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def write_copy(content)
    @carried.path.dirname.mkpath
    @carried.path.write(content)
  end

  # A Where table is expanded at class level, so its helpers are the class's.
  class << self
    # The template under a marker whose facts differ from the render's.
    def rendered(package: "ai-flow", version: "1.2.14", refresh: "dev deps update")
      "#{Dev::Lifecycle::WorkflowMarker.new(package:, version:, refresh:).line}\n#{TEMPLATE}"
    end

    def marked(package: "ai-flow", version: "1.2.14", refresh: "dev deps update", current:)
      STATE::Marked.new(package:, version:, refresh:, current:)
    end
  end

  test "the render is the marker line over the template" do
    Expect
    @carried.render(refresh: "dev deps update") == RENDERED
  end

  test "the state reads the copy's first line: #{what}" do
    Given
    write_copy(content) if content

    Expect
    @carried.state == expected

    Where
    what                                          | content                                | expected
    "no copy"                                     | nil                                    | STATE::Missing.new
    "a copy without the marker: the repo's own"   | "name: mine\n"                         | STATE::Unmarked.new
    "the render"                                  | RENDERED                               | marked(current: true)
    "the render under another refreshing command" | rendered(refresh: "dev up")            | marked(refresh: "dev up", current: true)
    "a marked copy whose body drifted"            | "#{MARKER}\nname: edited\n"            | marked(current: false)
    "a marked copy from another version"          | rendered(version: "1.2.9")             | marked(version: "1.2.9", current: false)
    "a marked copy of another package"            | rendered(package: "dev")               | marked(package: "dev", current: false)
    "the legacy line: dev's, unversioned, stale"  | "#{LEGACY}\n#{TEMPLATE}"               | marked(package: "dev", version: nil, refresh: "dev plan init", current: false)
    "the marker further down: not the first line" | "name: mine\n#{MARKER}\n"              | STATE::Unmarked.new
    "the marker alone, no body"                   | MARKER                                 | marked(current: false)
  end

  test "a directory at the copy's path is not the copy" do
    Given
    @carried.path.mkpath

    Expect
    @carried.state == STATE::Missing.new
  end

  test "write puts the render at the path, making the directory on the way, and reads back marked and current" do
    When
    @carried.write(refresh: "dev deps update")

    Then
    @carried.path.read == RENDERED
    @carried.state == STATE::Marked.new(package: "ai-flow", version: "1.2.14", refresh: "dev deps update", current: true)
  end

  test "converge brings the copy to the render under one frame and says what it did: #{what}" do
    Given
    write_copy(content) if content
    ui = RecordingUi.new

    When
    @carried.converge(ui: ui, title: "Commands workflow", created: "commit it.", refresh: "dev deps update")

    Then
    @carried.path.read == after
    ui.rows == [[:frame, "Commands workflow (#{@carried.path})", 0], [:note, line.call(@carried.path), 1]]

    Where
    what                       | content                    | after          | line
    "no copy: created"         | nil                        | RENDERED       | ->(path) { "{{v}} created #{path} — commit it." }
    "unmarked: left"           | "name: mine\n"             | "name: mine\n" | ->(path) { "#{path} is repo-owned (no marker) — left untouched." }
    "current: nothing to do"   | RENDERED                   | RENDERED       | ->(path) { "{{v}} #{path} is up to date." }
    "drifted body: updated"    | "#{MARKER}\nname: older\n" | RENDERED       | ->(path) { "{{v}} updated #{path} — review with `git diff`, then commit." }
    "another version: updated" | rendered(version: "1.2.9") | RENDERED       | ->(path) { "{{v}} updated #{path} — review with `git diff`, then commit." }
    "the legacy line: updated" | "#{LEGACY}\n#{TEMPLATE}"   | RENDERED       | ->(path) { "{{v}} updated #{path} — review with `git diff`, then commit." }
  end

  test "value semantics of the states: the memberless two by class, the marked one by its four facts" do
    Expect
    assert_value_semantics STATE::Missing.new, equal_to: STATE::Missing.new, unequal_to: [STATE::Unmarked.new]
    assert_value_semantics STATE::Unmarked.new, equal_to: STATE::Unmarked.new, unequal_to: [STATE::Missing.new]
    assert_value_semantics STATE::Marked.new(package: "dev", version: "0.9.56", refresh: "dev plan init", current: true),
      equal_to: STATE::Marked.new(package: "dev", version: "0.9.56", refresh: "dev plan init", current: true),
      unequal_to: [
        STATE::Marked.new(package: "ai-flow", version: "0.9.56", refresh: "dev plan init", current: true),
        STATE::Marked.new(package: "dev", version: nil, refresh: "dev plan init", current: true),
        STATE::Marked.new(package: "dev", version: "0.9.56", refresh: "dev up", current: true),
        STATE::Marked.new(package: "dev", version: "0.9.56", refresh: "dev plan init", current: false),
        STATE::Missing.new,
      ]
  end
end
