# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/workflow_demands"
require "fileutils"
require "pathname"
require "support/table_role_declarations"
require "tmpdir"

# What a repo's workflows ask of self-hosted runners (dev#1085): each
# `runs-on` form, GitHub's jobs left out, implicit labels dropped, a
# reusable workflow's roles read at its ref, an expression flagged, and
# each malformed file refused naming it.
transform!(RSpock::AST::Transformation)
class Dev::Fleet::WorkflowDemandsTest < Minitest::Test
  DEMANDS = Dev::Fleet::WorkflowDemands
  DEMAND = DEMANDS::Demand
  AI_COMMANDS = "d3mlabs/ai-flow/.github/workflows/ai-commands.yml@v1"

  def setup
    @root = Pathname(Dir.mktmpdir("workflow-demands-"))
    @roles = TableRoleDeclarations.new("d3mlabs/ai-flow@v1" => { "agent" => ["ai-ask", "ai-edit"], "orchestrator" => ["ai-orchestrator"] })
  end

  def teardown
    FileUtils.rm_rf(@root)
    super
  end

  def write_workflow(name, text)
    dir = @root / ".github/workflows"
    dir.mkpath
    (dir / name).write(text)
  end

  def demands
    DEMANDS.new(root: @root, roles: @roles).read
  end

  test "each self-hosted job is a demand for its labels as written, every runs-on form read; GitHub's jobs and a job naming no runner ask nothing; files come in name order" do
    Given
    write_workflow("ci.yml", <<~YAML)
      on: push
      jobs:
        unit:
          runs-on: ubuntu-latest
          steps: []
        unplaced:
          steps: []
        lane:
          runs-on: [self-hosted, Linux, X64, cellbound-3d, cellbound-3d]
          steps: []
        grouped:
          runs-on:
            group: ai-flow
            labels: [self-hosted, ai-ask]
          steps: []
        one_label:
          runs-on: self-hosted
          steps: []
    YAML
    write_workflow("build.yaml", "on: push\njobs:\n  build:\n    runs-on: [self-hosted, macOS, cellbound-3d]\n")

    Expect
    demands == [
      DEMAND.new(workflow: Pathname(".github/workflows/build.yaml"), job: "build", labels: ["cellbound-3d"], via: nil),
      DEMAND.new(workflow: Pathname(".github/workflows/ci.yml"), job: "lane", labels: ["cellbound-3d"], via: nil),
      DEMAND.new(workflow: Pathname(".github/workflows/ci.yml"), job: "grouped", labels: ["ai-ask"], via: nil),
      DEMAND.new(workflow: Pathname(".github/workflows/ci.yml"), job: "one_label", labels: [], via: nil),
    ]
    demands.first.to_s == ".github/workflows/build.yaml: job build"
    @roles.asked == []
  end

  test "a job calling another repo's reusable workflow demands each role that project declares at the ref; a local one is a file of its own" do
    Given
    write_workflow("ai.yml", <<~YAML)
      on: issue_comment
      jobs:
        commands:
          uses: #{AI_COMMANDS}
          secrets: inherit
        local:
          uses: ./.github/workflows/build.yml
        plain:
          uses: d3mlabs/dev/.github/workflows/lifecycle.yml@v0
    YAML

    When
    read = demands

    Then
    read == [
      DEMAND.new(workflow: Pathname(".github/workflows/ai.yml"), job: "commands", labels: ["ai-ask", "ai-edit"], via: "#{AI_COMMANDS}, role agent"),
      DEMAND.new(workflow: Pathname(".github/workflows/ai.yml"), job: "commands", labels: ["ai-orchestrator"], via: "#{AI_COMMANDS}, role orchestrator"),
    ]
    read.first.to_s == ".github/workflows/ai.yml: job commands (#{AI_COMMANDS}, role agent)"
    @roles.asked == ["d3mlabs/ai-flow@v1", "d3mlabs/dev@v0"]
  end

  test "a label that is an expression makes the demand dynamic: it is carried, and says so" do
    Given
    write_workflow("matrix.yml", "on: push\njobs:\n  build:\n    runs-on: [self-hosted, \"${{ matrix.lane }}\"]\n")

    Expect
    demands.first.labels == ["${{ matrix.lane }}"]
    demands.first.dynamic?
  end

  test "a checkout with no workflows dir, and a workflow with no jobs, demand nothing" do
    Given
    none = demands
    write_workflow("empty.yml", "name: nothing\n")

    Expect
    none == []
    demands == []
  end

  test "a workflow dev cannot read refuses naming the file: #{text.inspect}" do
    Given
    write_workflow("bad.yml", text)

    When
    demands

    Then
    e = raises DEMANDS::MalformedWorkflowError
    e.message == ".github/workflows/bad.yml: #{fragment}"

    Where
    text | fragment
    "- a\n- b\n" | "expected a mapping"
    "jobs: 3\n" | "`jobs:` is not a mapping"
    "jobs:\n  build: run\n" | "job build is not a mapping"
    "jobs:\n  build:\n    runs-on: 3\n" | "job build's `runs-on:` is 3, not a label, a list or a group form"
    "jobs:\n  build:\n    runs-on: { group: x, labels: { a: 1 } }\n" | "job build's `runs-on:` is {\"group\" => \"x\", \"labels\" => {\"a\" => 1}}, not a label, a list or a group form"
  end

  test "a workflow that is not YAML refuses with Psych's reason" do
    Given
    write_workflow("bad.yml", "jobs: [\n")

    When
    demands

    Then
    e = raises DEMANDS::MalformedWorkflowError
    e.message.start_with?(".github/workflows/bad.yml: ")
  end
end
