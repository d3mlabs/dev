# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/admitted_workflow"
require "dev/fleet/pinned_project"

transform!(RSpock::AST::Transformation)
class Dev::Fleet::AdmittedWorkflowTest < Minitest::Test
  def admitted(project: "ai-flow", path: ".github/workflows/ai-commands.yml")
    Dev::Fleet::AdmittedWorkflow.new(project: project, path: path)
  end

  test "an entry is its project and path, spelled as the pools file spells it" do
    When
    entry = admitted

    Then
    entry.project == "ai-flow"
    entry.path == ".github/workflows/ai-commands.yml"
    entry.to_s == "ai-flow: .github/workflows/ai-commands.yml"
    entry == admitted
    entry != admitted(path: ".github/workflows/origin-firing.yml")
  end

  test "the pin is GitHub's spelling at the series of the project's pinned version" do
    Expect
    admitted.pin(Dev::Fleet::PinnedProject.new(name: "ai-flow", repo: "d3mlabs/ai-flow", version: "1.3.0")) ==
      "d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v1"
    admitted(project: "dev", path: ".github/workflows/dev-plan-body.yml").pin(Dev::Fleet::PinnedProject.new(name: "dev", repo: "d3mlabs/dev", version: "0.9.52")) ==
      "d3mlabs/dev/.github/workflows/dev-plan-body.yml@refs/tags/v0"
  end

  test "a path outside the workflows directory (#{path.inspect}) names no reusable workflow" do
    When
    admitted(path: path)

    Then
    e = raises(Dev::Fleet::AdmittedWorkflow::PathOutsideWorkflowsError)
    e.message == "`ai-flow: #{path}` names no reusable workflow — a workflow's path is under .github/workflows/ " \
      "(`ai-flow: .github/workflows/<file>.yml`)"

    Where
    path                          | _
    "ai-commands.yml"             | nil
    "workflows/ai-commands.yml"   | nil
    ".github/workflows/"          | nil
    ""                            | nil
  end
end
