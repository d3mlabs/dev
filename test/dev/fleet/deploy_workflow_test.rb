# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/deploy_workflow"
require "dev/fleet/host_name"
require "dev/lifecycle/carried_workflow"
require "dev/lifecycle/shipped_workflow"
require "dev/version"
require "fileutils"
require "pathname"
require "tmpdir"
require "yaml"

# The contract between dev and the fleet workflow it ships (dev#1084):
# the file name, the marker, the inputs, the run-name and concurrency
# schemes, and that the shipped stub and dev's body honour them.
transform!(RSpock::AST::Transformation)
class Dev::Fleet::DeployWorkflowTest < Minitest::Test
  WORKFLOW = Dev::Fleet::DeployWorkflow
  STATE = Dev::Lifecycle::CarriedWorkflow::State
  # The body is dev's own `.github/workflows/dev-fleet.yml`, reached at
  # the gh channel's series tag; the stub under share/ is what a fleet
  # repo commits.
  BODY = Pathname(DEV_ROOT) / ".github" / "workflows" / WORKFLOW::FILE_NAME
  INPUTS = ["host", "generation", "verb", "asset", "id"].freeze

  def setup
    @root = Pathname(Dir.mktmpdir("deploy-workflow-"))
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # YAML 1.1 reads a bare `on:` key as the boolean.
  def triggers_of(file)
    YAML.safe_load(file.read).fetch(true)
  end

  def inputs_hold?(inputs)
    inputs.keys == INPUTS && inputs.values.all? { |input| input.fetch("type") == "string" && input.fetch("required") == true }
  end

  test "the fleet repo's copy lives at .github/workflows/dev-fleet.yml; dev's own is the template under share/workflows, without a marker line" do
    Given
    workflow = WORKFLOW.new(root: @root)

    Expect
    workflow.path == @root / ".github" / "workflows" / "dev-fleet.yml"
    workflow.source == Dev::Lifecycle::ShippedWorkflow::SHARE_DIR / "dev-fleet.yml"
    workflow.source.file?
    Dev::Lifecycle::WorkflowMarker.parse(workflow.source.read.lines.first.chomp).nil?
  end

  test "the carried copy is the template under dev's marker at the running version, refreshed by `dev fleet init`, owned by the marker" do
    Given
    workflow = WORKFLOW.new(root: @root)
    carried = workflow.carried
    missing = carried.state

    When "written, then edited with the marker kept, then the marker dropped"
    carried.write(refresh: WORKFLOW::REFRESH)
    written = [workflow.path.read, carried.state]
    workflow.path.write(workflow.path.read.sub("@v0", "@v1"))
    stale = carried.state
    workflow.path.write(workflow.source.read)

    Then
    missing == STATE::Missing.new
    written == [
      "# carried from dev #{Dev::Version.current} — do not hand-edit; run `dev fleet init` to refresh\n#{workflow.source.read}",
      STATE::Marked.new(package: "dev", version: Dev::Version.current, refresh: "dev fleet init", current: true),
    ]
    stale == STATE::Marked.new(package: "dev", version: Dev::Version.current, refresh: "dev fleet init", current: false)
    carried.state == STATE::Unmarked.new
  end

  test "the inputs are the stub's in its order, the verbs are plan and apply, and the run name is the stub's formula from them" do
    Expect
    WORKFLOW::INPUTS == INPUTS
    WORKFLOW::VERBS == ["plan", "apply"]
    WORKFLOW.run_name(host: Dev::Fleet::HostName.new("mac1"), generation: "2.4.0", verb: "apply", id: "20261231T183354Z-e723") ==
      "fleet apply mac1 2.4.0 20261231T183354Z-e723"
  end

  test "the shipped stub runs on workflow_dispatch alone with exactly dev's inputs, names the run and a per-host group that cancels nothing, reads contents alone, and forwards every input to the body at the series tag" do
    Given
    source = WORKFLOW.new(root: @root).source
    shipped = YAML.safe_load(source.read)
    triggers = triggers_of(source)
    job = shipped.fetch("jobs").values.first

    Expect
    triggers.keys == ["workflow_dispatch"]
    inputs_hold?(triggers.fetch("workflow_dispatch").fetch("inputs"))
    shipped.fetch("run-name") == "${{ format('fleet {0} {1} {2} {3}', inputs.verb, inputs.host, inputs.generation, inputs.id) }}"
    shipped.fetch("concurrency") == { "group" => "${{ format('fleet-host-{0}', inputs.host) }}", "cancel-in-progress" => false }
    shipped.fetch("permissions") == { "contents" => "read" }
    shipped.fetch("jobs").size == 1
    job.fetch("uses") == "#{WORKFLOW::BODY_PATH}@v0"
    WORKFLOW::BODY_PATH == "d3mlabs/dev/.github/workflows/dev-fleet.yml"
    job.fetch("with") == INPUTS.to_h { |input| [input, "${{ inputs.#{input} }}"] }
    !job.key?("steps") && !job.key?("secrets")
  end

  test "the body is callable alone with the stub's inputs, asks the same grant, lands on the host's management slot, downloads the asset from the fleet repo's release with the job's token and runs the verb as the `dev runner` step" do
    Given
    body = YAML.safe_load(BODY.read)
    triggers = triggers_of(BODY)
    job = body.fetch("jobs").values.first
    download, verb = job.fetch("steps")

    Expect
    triggers.keys == ["workflow_call"]
    inputs_hold?(triggers.fetch("workflow_call").fetch("inputs"))
    !triggers.fetch("workflow_call").key?("secrets")
    body.fetch("permissions") == { "contents" => "read" }
    job.fetch("runs-on") == ["self-hosted", "fleet", "host-${{ inputs.host }}"]
    job.fetch("steps").size == 2
    job.fetch("steps").none? { |step| step.key?("uses") }
    download.fetch("env") == { "GH_TOKEN" => "${{ github.token }}", "DEV_FLEET_GENERATION" => "${{ inputs.generation }}", "DEV_FLEET_ASSET" => "${{ inputs.asset }}" }
    download.fetch("run").include?("gh release download \"v$DEV_FLEET_GENERATION\" -R \"$GITHUB_REPOSITORY\" --pattern \"$DEV_FLEET_ASSET\" --clobber")
    verb.fetch("name") == WORKFLOW::VERB_STEP
    verb.fetch("env") == { "DEV_FLEET_VERB" => "${{ inputs.verb }}", "DEV_FLEET_ASSET" => "${{ inputs.asset }}" }
    verb.fetch("run").include?("plan|apply) ;;")
    verb.fetch("run").include?("dev runner \"$DEV_FLEET_VERB\" \"$DEV_FLEET_ASSET\" 2>&1 | tee -a \"$GITHUB_STEP_SUMMARY\" || status=$?")
    verb.fetch("run").include?("exit \"$status\"")
    # A project verb with no project here: the slots' own jobs trim their hosts' stores.
    job.fetch("steps").none? { |step| step.fetch("run").include?("dev cache gc") }
  end
end
