# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "fileutils"
require "pathname"
require "tmpdir"
require "yaml"

# The contract between dev and the plan workflow it ships: the file name,
# the marker, the inputs, the run-name and concurrency schemes, and that
# the shipped stub and its body honour them.
transform!(RSpock::AST::Transformation)
class Dev::Plan::DispatchWorkflowTest < Minitest::Test
  # The shipped file is the stub an adopter commits; the body it calls is
  # dev's own `.github/workflows/dev-plan-body.yml`, reached at the gh
  # channel's series tag. dev's `.github/workflows/dev-plan.yml` is the stub
  # itself: dev adopts its own plan workflow.
  WORKFLOWS = Pathname(DEV_ROOT) / ".github" / "workflows"
  BODY = WORKFLOWS / Dev::Plan::DispatchWorkflow::BODY_FILE_NAME
  STATE = Dev::Lifecycle::CarriedWorkflow::State
  INPUTS = ["plan", "node", "bases", "requester", "driver", "id", "model", "driver_run", "runner", "rework"].freeze
  # The stub requires the node (plans#139): a dispatch without one cannot be built; and the driver (dev#1293): every dispatch names who drives.
  REQUIRED = ["plan", "node", "requester", "driver", "id", "runner"].freeze
  # The body still accepts an empty node one release, for a stub from before plans#139, and an empty driver, for one from before dev#1293 (one-release alias).
  BODY_REQUIRED = ["plan", "requester", "id", "runner"].freeze
  SECRETS = ["AI_FLOW_APP_ID", "AI_FLOW_APP_PRIVATE_KEY"].freeze
  READ_GRANTS = { "contents" => "read", "actions" => "read", "pull-requests" => "read" }.freeze

  def setup
    @root = Pathname(Dir.mktmpdir("dispatch-workflow-"))
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  # YAML 1.1 reads a bare `on:` key as the boolean.
  def triggers_of(file)
    YAML.safe_load(file.read).fetch(true)
  end

  def inputs_hold?(inputs, required: REQUIRED)
    inputs.keys == INPUTS &&
      inputs.size <= Dev::Plan::DispatchWorkflow::INPUT_LIMIT &&
      inputs.values.all? { |input| input.fetch("type") == "string" } &&
      inputs.select { |_name, input| input.fetch("required") }.keys == required &&
      inputs.reject { |_name, input| input.fetch("required") }.values.all? { |input| input.fetch("default") == "" }
  end

  test "the project's copy lives at .github/workflows/dev-plan.yml; dev's own is the template under share/workflows, without a marker line" do
    Given
    workflow = Dev::Plan::DispatchWorkflow.new(root: @root)

    Expect
    workflow.path == @root / ".github" / "workflows" / "dev-plan.yml"
    workflow.source == Dev::Lifecycle::ShippedWorkflow::SHARE_DIR / "dev-plan.yml"
    workflow.source.file?
    Dev::Lifecycle::WorkflowMarker.parse(workflow.source.read.lines.first.chomp).nil?
  end

  test "the carried copy is the template under dev's marker at the running version, refreshed by `dev plan init`, owned by the marker" do
    Given
    workflow = Dev::Plan::DispatchWorkflow.new(root: @root)
    carried = workflow.carried
    missing = carried.state

    When "written, then edited with the marker kept, then the marker dropped"
    carried.write(refresh: Dev::Plan::DispatchWorkflow::REFRESH)
    written = [workflow.path.read, carried.state]
    workflow.path.write(workflow.path.read.sub("@v0", "@v1"))
    stale = carried.state
    workflow.path.write(workflow.source.read)

    Then
    missing == STATE::Missing.new
    written == [
      "# carried from dev #{Dev::Version.current} — do not hand-edit; run `dev plan init` to refresh\n#{workflow.source.read}",
      STATE::Marked.new(package: "dev", version: Dev::Version.current, refresh: "dev plan init", current: true),
    ]
    stale == STATE::Marked.new(package: "dev", version: Dev::Version.current, refresh: "dev plan init", current: false)
    carried.state == STATE::Unmarked.new
  end

  test "the input names are the stub's, in its order, under GitHub's ten-key limit, and each the verb reads has its environment name — the driver's apart from the `plan.driver` setting's" do
    Expect
    Dev::Plan::DispatchWorkflow::INPUTS == INPUTS
    Dev::Plan::DispatchWorkflow::INPUTS.size <= Dev::Plan::DispatchWorkflow::INPUT_LIMIT
    Dev::Plan::DispatchWorkflow::INPUT_ENV.keys == INPUTS - [Dev::Plan::DispatchWorkflow::RUNNER_INPUT]
    Dev::Plan::DispatchWorkflow::INPUT_ENV.values.all? { |name| name.start_with?("DEV_PLAN_") }
    Dev::Plan::DispatchWorkflow::INPUT_ENV.values.uniq.size == Dev::Plan::DispatchWorkflow::INPUT_ENV.size
    Dev::Plan::DispatchWorkflow::DISPATCH_DRIVER_ENV != Dev::Settings::KNOWN_KEYS.fetch(Dev::Settings::PLAN_DRIVER_KEY)
    Dev::Plan::DispatchWorkflow::SECRETS == SECRETS
  end

  test "the shipped stub runs on workflow_dispatch alone, declares exactly the inputs dev sends with the node (plans#139) and the driver (dev#1293) required, names the run and its group from them, grants reads, and forwards inputs and secrets to the body at the series tag" do
    Given
    source = Dev::Plan::DispatchWorkflow.new(root: @root).source
    shipped = YAML.safe_load(source.read)
    triggers = triggers_of(source)
    job = shipped.fetch("jobs").values.first

    Expect
    triggers.keys == ["workflow_dispatch"]
    inputs_hold?(triggers.fetch("workflow_dispatch").fetch("inputs"))
    triggers.fetch("workflow_dispatch").fetch("inputs").fetch("node").key?("default") == false
    shipped.fetch("run-name") == "${{ format('plan build-node {0} {1} {2}', inputs.plan, inputs.node, inputs.id) }}"
    shipped.fetch("concurrency") == {
      "group" => "${{ format('plan-node-{0}', inputs.node) }}",
      "cancel-in-progress" => false,
    }
    shipped.fetch("permissions") == READ_GRANTS
    shipped.fetch("jobs").size == 1
    # The path is the one the queue notice names for the group's `workflows:`; the ref is the gh channel's series.
    job.fetch("uses") == "#{Dev::Plan::DispatchWorkflow::BODY_PATH}@v0"
    Dev::Plan::DispatchWorkflow::BODY_PATH == "d3mlabs/dev/.github/workflows/dev-plan-body.yml"
    job.fetch("with") == INPUTS.to_h { |input| [input, "${{ inputs.#{input} }}"] }
    job.fetch("secrets") == SECRETS.to_h { |secret| [secret, "${{ secrets.#{secret} }}"] }
    job.key?("steps") == false
  end

  test "dev adopts its own plan workflow: the body's file name is not the stub's, and dev's checkout carries the stub at the stub's path, dev's render" do
    Given "the carried copy as `dev plan init` manages it in dev's own checkout"
    carried = Dev::Plan::DispatchWorkflow.new(root: Pathname(DEV_ROOT)).carried
    copy = carried.state
    _marker, _newline, body = carried.path.read.partition("\n")

    Expect "marked as dev's, its body the template — the version line is `dev plan init`'s to refresh after a release bumps VERSION"
    Dev::Plan::DispatchWorkflow::BODY_FILE_NAME != Dev::Plan::DispatchWorkflow::FILE_NAME
    BODY.file?
    carried.path == WORKFLOWS / Dev::Plan::DispatchWorkflow::FILE_NAME
    copy.is_a?(STATE::Marked)
    [copy.package, copy.refresh] == ["dev", "dev plan init"]
    body == Dev::Plan::DispatchWorkflow.new(root: Pathname(DEV_ROOT)).source.read
  end

  test "the body is callable alone, takes the stub's inputs and secrets by the same names — the node and the driver optional one release more, for a stub from before plans#139 or dev#1293 — asks the same grants, and runs on the self-hosted runners carrying the label" do
    Given
    body = YAML.safe_load(BODY.read)
    triggers = triggers_of(BODY)
    job = body.fetch("jobs").values.first

    Expect
    triggers.keys == ["workflow_call"]
    inputs_hold?(triggers.fetch("workflow_call").fetch("inputs"), required: BODY_REQUIRED)
    triggers.fetch("workflow_call").fetch("secrets").keys == SECRETS
    triggers.fetch("workflow_call").fetch("secrets").values.all? { |secret| secret.fetch("required") }
    body.fetch("permissions") == READ_GRANTS
    job.fetch("runs-on") == ["self-hosted", "${{ inputs.runner }}"]
    job.fetch("steps").map { |step| step["uses"] }.compact ==
      ["actions/checkout@v4", "d3mlabs/dev/up@main", "actions/create-github-app-token@bcd2ba49218906704ab6c1aa796996da409d3eb1"]
  end

  test "the job's first step after setup is the already-underway check, read with the job's own token, and it gates the mint and the verb" do
    Given
    steps = YAML.safe_load(BODY.read).fetch("jobs").values.first.fetch("steps")
    underway = steps[2]
    mint = steps.find { |step| step["id"] == "app-token" }
    verb = steps.find { |step| step["name"] == "Run the verb" }

    Expect "the check lists open PRs on the node's branch — a rework's input, not underway work, so skipped for one (dev#1339) — and earlier in-progress runs of the same name"
    underway.fetch("id") == "underway"
    underway.fetch("env") == {
      "GH_TOKEN" => "${{ github.token }}",
      "DEV_PLAN_PLAN" => "${{ inputs.plan }}",
      "DEV_PLAN_NODE" => "${{ inputs.node }}",
      "DEV_PLAN_REWORK" => "${{ inputs.rework }}",
    }
    underway.fetch("run").include?("if [ \"$DEV_PLAN_REWORK\" != true ]; then\n    heads=\"$(gh pr list --state open")
    underway.fetch("run").include?("gh run list --workflow dev-plan.yml --status in_progress")
    underway.fetch("run").include?("plan build-node $DEV_PLAN_PLAN $DEV_PLAN_NODE ")
    underway.fetch("run").include?("plan build $DEV_PLAN_PLAN ")
    underway.fetch("run").include?("::notice::already underway")
    mint.fetch("if") == "${{ steps.underway.outputs.underway != 'true' }}"
    verb.fetch("if") == "${{ steps.underway.outputs.underway != 'true' }}"
  end

  test "the identity step mints the App token from the adopter's secrets, and the verb step alone carries it as GH_TOKEN with the dispatch on the environment" do
    Given
    steps = YAML.safe_load(BODY.read).fetch("jobs").values.first.fetch("steps")
    mint = steps.find { |step| step["id"] == "app-token" }
    verb = steps.find { |step| step["name"] == "Run the verb" }
    others = steps - [verb]

    Expect
    mint.fetch("with") == { "app-id" => "${{ secrets.AI_FLOW_APP_ID }}", "private-key" => "${{ secrets.AI_FLOW_APP_PRIVATE_KEY }}" }
    verb.fetch("env").fetch("GH_TOKEN") == "${{ steps.app-token.outputs.token }}"
    verb.fetch("env").except("GH_TOKEN") ==
      Dev::Plan::DispatchWorkflow::INPUT_ENV.to_h { |input, env| [env, "${{ inputs.#{input} }}"] }
    others.none? { |step| step.dig("env", "GH_TOKEN") == "${{ steps.app-token.outputs.token }}" }
    verb.fetch("run").include?("dev plan build-node \"$DEV_PLAN_PLAN\" \"$DEV_PLAN_NODE\"\n")
    # A rework dispatch (dev#1339) runs the same verb with `--rework`, the one flag the dispatch carries.
    verb.fetch("run").include?("elif [ \"$DEV_PLAN_REWORK\" = true ]; then\n  dev plan build-node \"$DEV_PLAN_PLAN\" \"$DEV_PLAN_NODE\" --rework\n")
    # An empty node is a sub-plan driver's dispatch from a stub before plans#139: run under a deprecation warning this release, refused next.
    verb.fetch("run").include?("if [ -z \"$DEV_PLAN_NODE\" ]; then\n  echo \"::warning::deprecated: a dispatch without a node is a sub-plan's driver, which plans#139 retired")
    verb.fetch("run").include?("dev plan build \"$DEV_PLAN_PLAN\" --watch\n")
    !verb.fetch("run").include?("--yes")
    !verb.fetch("run").include?("--subtree")
    !verb.fetch("run").include?("--reach")
  end

  test "the body ends with `dev cache gc`, whatever the verb concluded" do
    Given
    last = YAML.safe_load(BODY.read).fetch("jobs").values.first.fetch("steps").last

    Expect
    last.fetch("run") == "dev cache gc"
    last.fetch("if") == "always()"
  end
end
