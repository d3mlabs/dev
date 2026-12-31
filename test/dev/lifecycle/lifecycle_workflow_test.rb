# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/lifecycle"
require "fileutils"
require "pathname"
require "tmpdir"
require "yaml"

# The contract between dev and the generic workflow it ships: the file
# name, the inputs, and that the shipped file honours them.
transform!(RSpock::AST::Transformation)
class Dev::Lifecycle::LifecycleWorkflowTest < Minitest::Test
  def setup
    @root = Pathname(Dir.mktmpdir("lifecycle-workflow-"))
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  test "the project's copy lives at .github/workflows/dev-lifecycle.yml; dev's own is under share/workflows and exists" do
    Given
    workflow = Dev::Lifecycle::LifecycleWorkflow.new(root: @root)

    Expect
    workflow.path == @root / ".github" / "workflows" / "dev-lifecycle.yml"
    workflow.source.file?
    workflow.source == Dev::Lifecycle::ShippedWorkflow::SHARE_DIR / "dev-lifecycle.yml"
  end

  test "a project without the copy is refused with the copy named, source included" do
    Given
    workflow = Dev::Lifecycle::LifecycleWorkflow.new(root: @root)

    When
    workflow.assert_installed!

    Then
    error = raises(Dev::Lifecycle::ShippedWorkflow::WorkflowMissingError)
    error.message == "#{@root} has no .github/workflows/dev-lifecycle.yml: the remote dispatch runs dev's generic workflow from the " \
      "project's checkout — copy it in and commit it (mkdir -p .github/workflows && cp #{workflow.source} " \
      ".github/workflows/dev-lifecycle.yml)"
  end

  test "a project whose copy carries dev's marker at another dev's version is refused naming both versions and the marker's refresh" do
    Given "a copy an older dev rendered under the marker"
    workflow = Dev::Lifecycle::LifecycleWorkflow.new(root: @root)
    workflow.path.dirname.mkpath
    workflow.path.write("# carried from dev 0.0.1 — do not hand-edit; run `dev up` to refresh\n#{workflow.source.read}")

    When
    workflow.assert_installed!

    Then
    error = raises(Dev::Lifecycle::ShippedWorkflow::WorkflowStaleError)
    error.message == "#{@root}'s .github/workflows/dev-lifecycle.yml was rendered from dev 0.0.1 and this dev is " \
      "#{Dev::Version.current} — run `dev up` and commit the update, or drop the marker to own the copy"
  end

  test "a project carrying the copy is ready: #{what}" do
    Given
    workflow = Dev::Lifecycle::LifecycleWorkflow.new(root: @root)
    workflow.path.dirname.mkpath
    workflow.path.write(content.call(workflow))

    When
    workflow.assert_installed!

    Then "nothing raised"
    workflow.path.file?

    Where
    what                                              | content
    "the cp the refusal names"                        | ->(w) { w.source.read }
    "a copy without the marker, edited: the repo's"   | ->(w) { w.source.read.sub("@v0", "@main") }
  end

  test "the inputs are the invocation as one verbs entry, the label, and fetch as the word the workflow's boolean input reads: #{what}" do
    Given
    workflow = Dev::Lifecycle::LifecycleWorkflow.new(root: @root)

    Expect
    workflow.inputs(Dev::Lifecycle::VerbInvocation.new(words: ["package", "x", "--no-build"], fetch:), runner: "box") ==
      { "verbs" => "package x --no-build", "runner" => "box", "fetch" => expected }

    Where
    what          | fetch                                                                | expected
    "no fetch"    | nil                                                                  | "false"
    "with fetch"  | Dev::Lifecycle::ArtifactFetch.new(name: "x", into: Pathname("/s/x")) | "true"
  end

  # The shipped file is the stub an adopter commits; the body it calls is
  # dev's own `.github/workflows/dev-lifecycle.yml`, reached at the gh
  # channel's series tag (dev#766).
  BODY = Pathname(DEV_ROOT) / ".github" / "workflows" / "dev-lifecycle.yml"
  INPUTS = ["fetch", "runner", "verbs"].freeze

  # YAML 1.1 reads a bare `on:` key as the boolean.
  def triggers_of(file)
    YAML.safe_load(file.read).fetch(true)
  end

  def inputs_hold?(inputs)
    inputs.keys.sort == INPUTS &&
      inputs.fetch("verbs").fetch("required") && inputs.fetch("verbs").fetch("type") == "string" &&
      inputs.fetch("runner").fetch("required") && inputs.fetch("runner").fetch("type") == "string" &&
      inputs.fetch("fetch").fetch("type") == "boolean" && inputs.fetch("fetch").fetch("default") == false
  end

  test "the shipped stub runs on workflow_dispatch alone, declares exactly the inputs dev sends, grants the token contents: write, and forwards the inputs to the body at the series tag" do
    Given
    source = Dev::Lifecycle::LifecycleWorkflow.new(root: @root).source
    shipped = YAML.safe_load(source.read)
    triggers = triggers_of(source)
    job = shipped.fetch("jobs").values.first

    Expect
    triggers.keys == ["workflow_dispatch"]
    inputs_hold?(triggers.fetch("workflow_dispatch").fetch("inputs"))
    shipped.fetch("permissions") == { "contents" => "write" }
    shipped.fetch("jobs").size == 1
    job.fetch("uses") == "d3mlabs/dev/.github/workflows/dev-lifecycle.yml@v0"
    job.fetch("with") == INPUTS.to_h { |input| [input, "${{ inputs.#{input} }}"] }
    job.key?("steps") == false
  end

  test "the body is callable alone, takes the stub's inputs by the same names and types, and runs on the self-hosted runners carrying the label" do
    Given
    body = YAML.safe_load(BODY.read)
    triggers = triggers_of(BODY)
    job = body.fetch("jobs").values.first

    Expect
    triggers.keys == ["workflow_call"]
    inputs_hold?(triggers.fetch("workflow_call").fetch("inputs"))
    job.fetch("runs-on") == ["self-hosted", "${{ inputs.runner }}"]
    job.fetch("steps").map { |step| step["uses"] }.compact == ["actions/checkout@v4", "d3mlabs/dev/up@main", "actions/upload-artifact@v4"]
    job.fetch("steps").first.fetch("with") == { "clean" => false }
    job.fetch("steps").any? { |step| step["id"] == "verbs" && step.dig("env", "DEV_LIFECYCLE_VERBS") == "${{ inputs.verbs }}" }
    job.fetch("steps")[-2].fetch("with").fetch("name") == "${{ steps.verbs.outputs.artifact }}"
    job.fetch("steps")[-2].fetch("with").fetch("path") == "${{ steps.verbs.outputs.artifact_files }}"
  end

  test "a fetch the verbs named nothing for fails the job before the upload, instead of skipping it" do
    Given
    steps = YAML.safe_load(BODY.read).fetch("jobs").values.first.fetch("steps")
    refusal, upload = steps[-3], steps[-2]

    Expect "the refusal runs exactly when fetch was asked and no artifact was named; the upload runs whenever fetch was asked"
    refusal.fetch("if") == "${{ inputs.fetch && steps.verbs.outputs.artifact == '' }}"
    refusal.fetch("run").include?("exit 1")
    refusal.fetch("run").include?("::error::")
    upload.fetch("if") == "${{ inputs.fetch }}"
  end

  test "the body ends with `dev cache gc`, whatever the verbs concluded: the lifecycle run is the moment the store grew" do
    Given
    last = YAML.safe_load(BODY.read).fetch("jobs").values.first.fetch("steps").last

    Expect
    last.fetch("run") == "dev cache gc"
    last.fetch("if") == "always()"
  end

  # What a verb writes to the forge — a release's assets under `release
  # <version> <target>`,
  # the series tag under `deploy gh` — it writes as the job; what `dev up`
  # reads, it reads as the host, whose identity writes nowhere (dev#310).
  # The grant is the stub's (a called workflow cannot raise it); the body
  # asks for the same and places the token.
  test "the body's job token can write contents and is gh's credential on the verbs step alone" do
    Given
    body = YAML.safe_load(BODY.read)
    steps = body.fetch("jobs").values.first.fetch("steps")
    verbs = steps.find { |step| step["id"] == "verbs" }
    others = steps - [verbs]

    Expect
    body.fetch("permissions") == { "contents" => "write" }
    verbs.fetch("env").fetch("GH_TOKEN") == "${{ github.token }}"
    others.none? { |step| step.dig("env", "GH_TOKEN") }
    body.fetch("jobs").values.first.key?("env") == false
  end
end
