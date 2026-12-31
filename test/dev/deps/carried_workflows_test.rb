# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/deps/carried_workflows"
require "dev/deps/carry"
require "dev/deps/declaration"
require "dev/deps/dependency"
require "dev/deps/gh_integration"
require "dev/deps/integration"
require "dev/deps/local_store"
require "dev/deps/lockfile"
require "dev/deps/requirement"
require "dev/deps/scoped_declaration"
require "dev/lifecycle/workflow_marker"
require "fileutils"
require "pathname"
require "tmpdir"
require "support/recording_ui"

# An integration that publishes a fixture tree when asked to install: what a
# gh install leaves in the store, without the network.
class PublishingIntegration < Dev::Deps::Integration
  attr_reader :installed

  def initialize(store:, tree:)
    super(repository: nil, store:, ui: RecordingUi.new)
    @tree = tree
    @installed = []
  end

  def install_all(dependencies)
    @installed.concat(dependencies)
    dependencies.each { |dep| @tree.call(dep) }
  end
end

# The workflow files a carrying row brings into the project, rendered from
# the package's tree in a store under a temp dir, against a fixture lock.
transform!(RSpock::AST::Transformation)
class Dev::Deps::CarriedWorkflowsTest < Minitest::Test
  TEMPLATE = "name: ai-commands\non: issue_comment\n"
  OTHER_TEMPLATE = "name: ai-learn\non: pull_request\n"
  MARKER = Dev::Lifecycle::WorkflowMarker.new(package: "ai-flow", version: "1.2.15", refresh: "dev deps update").line

  def setup
    @dir = Pathname(Dir.mktmpdir("dev-carried-workflows-test-"))
    @project = @dir / "project"
    @project.mkpath
    @store = Dev::Deps::LocalStore.new(data_root: (@dir / "store").to_s)
    @ui = RecordingUi.new
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def pin(name: "ai-flow", version: "1.2.15", integration: :gh)
    Dev::Deps::Dependency.new(
      name:, integration:, group: :build, version:, hash: nil,
      metadata: integration == :gh ? { "repo" => "d3mlabs/#{name}" } : {},
    )
  end

  def row(name: "ai-flow", integration: :gh, carries: [Dev::Deps::Carry::Workflows])
    Dev::Deps::ScopedDeclaration.new(
      declaration: Dev::Deps::Declaration.new(name:, integration:, requirement: Dev::Deps::Requirement::Any.new),
      carries:,
    )
  end

  # The package's tree in the store at the pin's version, with the files
  # under workflows/ given (none: a package shipping no workflows/).
  def publish(dep, workflows: { "ai-commands.yml" => TEMPLATE })
    @store.build_tree(Dev::Deps::GhIntegration.tree_key(dep)) do |tree|
      (tree / "bin").mkpath
      workflows.each do |file, body|
        (tree / "workflows").mkpath
        (tree / "workflows" / file).write(body)
      end
    end
  end

  def render(declarations, pins, integrations: {})
    Dev::Deps::CarriedWorkflows.new(project_root: @project, store: @store, integrations:, ui: @ui)
      .render(declarations, Dev::Deps::Lockfile.new(pins))
  end

  def copy(file = "ai-commands.yml")
    @project / ".github" / "workflows" / file
  end

  test "renders each file of the package's workflows/ beside the lock, marked with the package, the locked version and dev deps update" do
    Given "a carrying row, its pin, and the package's tree shipping two workflows"
    publish(pin, workflows: { "ai-learn.yml" => OTHER_TEMPLATE, "ai-commands.yml" => TEMPLATE })

    When "rendering"
    render([row], [pin])

    Then "each lands at .github/workflows/<file> as the marked template, and each render is printed, sorted by file"
    copy.read == "#{MARKER}\n#{TEMPLATE}"
    copy("ai-learn.yml").read == "#{MARKER}\n#{OTHER_TEMPLATE}"
    @ui.rows == [
      [:frame, "ai-flow carries (#{copy})", 0],
      [:note, "{{v}} created #{copy} — commit it.", 1],
      [:frame, "ai-flow carries (#{copy("ai-learn.yml")})", 0],
      [:note, "{{v}} created #{copy("ai-learn.yml")} — commit it.", 1],
    ]
  end

  test "a marked copy behind the render is updated; a current one is left and said so" do
    Given "the tree, and a copy rendered from the previous version"
    publish(pin)
    copy.dirname.mkpath
    copy.write("#{Dev::Lifecycle::WorkflowMarker.new(package: "ai-flow", version: "1.2.14", refresh: "dev deps update").line}\nname: old\n")

    When "rendering twice"
    render([row], [pin])
    render([row], [pin])

    Then "the first brings the copy to the render, the second finds it current"
    copy.read == "#{MARKER}\n#{TEMPLATE}"
    @ui.rows.select { |kind, _, _| kind == :note } == [
      [:note, "{{v}} updated #{copy} — review with `git diff`, then commit.", 1],
      [:note, "{{v}} #{copy} is up to date.", 1],
    ]
  end

  test "a copy without the marker is the repo's: left alone and reported" do
    Given "the tree, and the repo's own workflow at the file's path"
    publish(pin)
    copy.dirname.mkpath
    copy.write("name: ours\n")

    When
    render([row], [pin])

    Then
    copy.read == "name: ours\n"
    @ui.rows == [[:frame, "ai-flow carries (#{copy})", 0], [:note, "#{copy} is repo-owned (no marker) — left untouched.", 1]]
  end

  test "a row without carries: renders nothing, and so does a pin no row carries — a transitive dependency with workflows/" do
    Given "two packages shipping workflows; one row consuming the first, the second only pinned"
    publish(pin, workflows: { "ai-commands.yml" => TEMPLATE })
    publish(pin(name: "transitive"), workflows: { "transitive.yml" => TEMPLATE })

    When
    render([row(carries: [])], [pin, pin(name: "transitive")])

    Then
    !(@project / ".github").exist?
    @ui.rows == []
  end

  test "a carrying row the lock does not pin yet renders nothing until its lock comes" do
    Given "a carrying row and a lock without its pin"
    publish(pin)

    When
    render([row], [])

    Then
    !(@project / ".github").exist?
    @ui.rows == []
  end

  test "a tree the store does not hold is installed through the pin's integration first, then read" do
    Given "a carrying row whose tree is not in the store, and an integration that publishes it on install"
    integration = PublishingIntegration.new(store: @store, tree: ->(dep) { publish(dep) })

    When
    render([row], [pin], integrations: { gh: integration })

    Then "the pin installed in a frame of its own, and the copy rendered from the tree it published"
    integration.installed == [pin]
    copy.read == "#{MARKER}\n#{TEMPLATE}"
    @ui.rows.first == [:frame, "gh: ai-flow 1.2.15 (carried)", 0]
    @ui.rows.last == [:note, "{{v}} created #{copy} — commit it.", 1]
  end

  test "an install after which the store still holds no tree is refused, naming the placement" do
    Given "an integration whose install publishes nothing"
    integration = PublishingIntegration.new(store: @store, tree: ->(_dep) {})

    When
    render([row], [pin], integrations: { gh: integration })

    Then
    e = raises Dev::Deps::CarriedWorkflows::TreeNotHeldError
    e.message == "gh ai-flow 1.2.15: installed, and the store holds no tree at #{Dev::Deps::Integration::TREES_ROOT}/gh/d3mlabs/ai-flow/1.2.15"
  end

  test "a carrying row whose package ships no workflows/ is a typed refusal naming the target's files entry" do
    Given "the tree without a workflows/ directory"
    publish(pin, workflows: {})

    When
    render([row], [pin])

    Then
    e = raises Dev::Deps::CarriedWorkflows::NoWorkflowsCarriedError
    e.message == "gh \"ai-flow\" carries: :workflows, and ai-flow 1.2.15 ships no workflows/ — " \
      "a package its adopters carry lists /workflows in its target's files:"
  end

  test "a carrying row whose integration places no tree is a typed refusal naming the ones that do" do
    Given "a brew row carrying workflows"
    brew = pin(name: "jq", integration: :brew)

    When
    render([row(name: "jq", integration: :brew)], [brew])

    Then
    e = raises Dev::Deps::CarriedWorkflows::CarriesNoTreeError
    e.message == "brew \"jq\" carries: :workflows, and a brew row places no tree — " \
      "carries: is for a row whose package ships a tree (cmake, url, gh, steam, wwise)"
  end
end
