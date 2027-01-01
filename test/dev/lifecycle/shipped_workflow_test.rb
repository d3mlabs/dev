# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle/shipped_workflow"
require "dev/version"
require "fileutils"
require "pathname"
require "tmpdir"

# A workflow dev ships as a project carries it: both copies' paths, the
# `cp` that makes the project's, the copy's state read through the marker
# with dev as the package, and the refusal a dispatching verb gives a
# missing or drifted copy — spelled once for every shipped workflow.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::ShippedWorkflowTest < Minitest::Test
  SHIPPED = Dev::Lifecycle::ShippedWorkflow
  STATE = Dev::Lifecycle::CarriedWorkflow::State
  VERSION = "0.9.56"

  def setup
    @root = Pathname(Dir.mktmpdir("shipped-workflow-"))
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def shipped(file_name = "dev-lifecycle.yml")
    SHIPPED.new(file_name: file_name, root: @root, version: VERSION)
  end

  test "dev's copy is under share/workflows and the project's under .github/workflows, both by the file name" do
    Given
    workflow = shipped("dev-publish-rubygems.yml")

    Expect
    workflow.file_name == "dev-publish-rubygems.yml"
    workflow.source == SHIPPED::SHARE_DIR / "dev-publish-rubygems.yml"
    workflow.source.dirname.basename.to_s == "workflows"
    workflow.source.dirname.dirname.basename.to_s == "share"
    workflow.project_path == Pathname(".github/workflows/dev-publish-rubygems.yml")
    workflow.path == @root / ".github" / "workflows" / "dev-publish-rubygems.yml"
  end

  test "the version defaults to the running dev's" do
    Expect
    SHIPPED.new(file_name: "dev-lifecycle.yml", root: @root).carried.render(refresh: "dev up").lines.first ==
      "# carried from dev #{Dev::Version.current} — do not hand-edit; run `dev up` to refresh\n"
  end

  test "installed? is whether the project carries the copy as a file" do
    Given
    workflow = shipped
    missing = workflow.installed?

    When "the copy the instruction names is made"
    workflow.path.dirname.mkpath
    FileUtils.cp(workflow.source, workflow.path)

    Then
    missing == false
    workflow.installed? == true
  end

  test "a directory at the copy's path is not the copy" do
    Given
    workflow = shipped
    workflow.path.mkpath

    Expect
    workflow.installed? == false
  end

  test "the copy instruction is the mkdir and the cp from dev's copy to the project's" do
    Given
    workflow = shipped("dev-publish-rubygems.yml")

    Expect
    workflow.copy_instruction ==
      "mkdir -p .github/workflows && cp #{SHIPPED::SHARE_DIR}/dev-publish-rubygems.yml .github/workflows/dev-publish-rubygems.yml"
  end

  test "the carried copy is dev's template at the running version, read back through the marker: #{what}" do
    Given
    workflow = shipped
    workflow.path.dirname.mkpath
    workflow.path.write(content.call(workflow)) if content

    Expect
    workflow.carried.path == workflow.path
    workflow.carried.state == expected

    Where
    what                                 | content                                                                    | expected
    "no copy"                            | nil                                                                        | STATE::Missing.new
    "the cp: unmarked, the repo's"       | ->(w) { w.source.read }                                                    | STATE::Unmarked.new
    "this dev's render"                  | ->(w) { w.carried.render(refresh: "dev up") }                              | STATE::Marked.new(package: "dev", version: VERSION, refresh: "dev up", current: true)
    "an older dev's render"              | ->(w) { w.carried.render(refresh: "dev up").sub(VERSION, "0.9.50") }       | STATE::Marked.new(package: "dev", version: "0.9.50", refresh: "dev up", current: false)
    "this dev's render, edited under it" | ->(w) { w.carried.render(refresh: "dev up").sub("@v0", "@v1") }            | STATE::Marked.new(package: "dev", version: VERSION, refresh: "dev up", current: false)
  end

  test "assert_current! refuses a project without the copy, naming the verb's purpose and the cp" do
    Given
    workflow = shipped

    When
    workflow.assert_current!(purpose: "the remote dispatch runs it")

    Then
    error = raises(SHIPPED::WorkflowMissingError)
    error.message == "#{@root} has no .github/workflows/dev-lifecycle.yml: the remote dispatch runs it — copy it in and commit it " \
      "(mkdir -p .github/workflows && cp #{workflow.source} .github/workflows/dev-lifecycle.yml)"
  end

  test "assert_current! refuses a marked copy that is not this dev's render, the version found against the running dev's: #{what}" do
    Given
    workflow = shipped
    workflow.path.dirname.mkpath
    workflow.path.write(content.call(workflow))

    When
    workflow.assert_current!(purpose: "the remote dispatch runs it")

    Then
    error = raises(SHIPPED::WorkflowStaleError)
    error.message == "#{@root}'s .github/workflows/dev-lifecycle.yml #{reason} — run `#{refresh}` and commit the update, " \
      "or drop the marker to own the copy"

    Where
    what                        | content                                                                          | reason                                                                       | refresh
    "an older dev's render"     | ->(w) { w.carried.render(refresh: "dev up").sub(VERSION, "0.9.50") }             | "was rendered from dev 0.9.50 and this dev is 0.9.56"                        | "dev up"
    "a newer dev's render"      | ->(w) { w.carried.render(refresh: "dev up").sub(VERSION, "0.9.60") }             | "was rendered from dev 0.9.60 and this dev is 0.9.56"                        | "dev up"
    "this dev's render, edited" | ->(w) { w.carried.render(refresh: "dev up").sub("@v0", "@v1") }                  | "is marked as dev 0.9.56's render, this dev's, but differs from it"          | "dev up"
    "another package's render"  | ->(w) { w.carried.render(refresh: "dev deps update").sub("from dev", "from ai-flow") } | "is ai-flow's render, not dev's"                                       | "dev deps update"
    "the legacy line"           | ->(w) { "# mirrored from dev share/workflows/dev-lifecycle.yml — do not hand-edit; run `dev plan init` to update\n#{w.source.read}" } | "carries dev's marker from before it named a version (this dev is 0.9.56)" | "dev plan init"
  end

  test "assert_current! passes this dev's render, and an unmarked copy — the repo's own, edited or not: #{what}" do
    Given
    workflow = shipped
    workflow.path.dirname.mkpath
    workflow.path.write(content.call(workflow))

    When
    workflow.assert_current!(purpose: "the remote dispatch runs it")

    Then "nothing raised"
    workflow.installed?

    Where
    what                       | content
    "this dev's render"        | ->(w) { w.carried.render(refresh: "dev up") }
    "the cp, verbatim"         | ->(w) { w.source.read }
    "the cp, edited"           | ->(w) { w.source.read.sub("@v0", "@v1") }
    "the repo's own workflow"  | ->(_w) { "name: the repo's own\non: push\n" }
  end
end
