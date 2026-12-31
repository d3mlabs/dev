# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/enrolled"
require "dev/fleet/group_deployer"
require "dev/runner_group_contract"
require "dev/runner_groups"
require "support/fake_fleet_github"
require "support/fleet_fixtures"
require "support/recording_ui"

# The GitHub half of a fleet deploy (dev#1084): the plan's runner groups
# created or amended, pinned and their selection written from `repos:`,
# against a stateful fake of GitHub's Actions API. Every refusal
# `register` makes at admit is made here first, since the writes are
# RunnerGroups' own.
transform!(RSpock::AST::Transformation)
class Dev::Fleet::GroupDeployerTest < Minitest::Test
  include FleetFixtures

  ORG = "d3mlabs"

  def setup
    @github = FakeFleetGithub.new
    @ui = RecordingUi.new
  end

  def deployer
    Dev::Fleet::GroupDeployer.new(groups: Dev::RunnerGroups.new(registry: @github), reader: Dev::Fleet::Enrolled::GroupReader.new(registry: @github))
  end

  test "a group the org lacks is created pinned to the plan's workflows, then each declared repo admitted, in plan order — one frame per group" do
    Given
    plan = fleet_plan(groups: [agent_group])

    When
    deployer.converge!(plan, ui: @ui)

    Then "one create, then the selection written repo by repo (each write the whole selection so far)"
    @github.writes.map(&:first) == [:create_group, :select, :select]
    @github.writes.first == [:create_group, ORG, "ai-flow", "selected", [AGENT_PIN]]
    @github.selected(ORG, "ai-flow") == ["d3mlabs/dev", "d3mlabs/plans"]
    @ui.rows.select { |kind, _text, _depth| kind == :frame } == [[:frame, "group d3mlabs:ai-flow", 0]]
  end

  test "a group already as declared is written nothing; a drifted pin is re-converged and a repo the selection lacks admitted; a repo the plan dropped is excluded" do
    Given "GitHub pins the group to an older ref and selects dev with a repo the plan no longer names"
    @github.holding_group(ORG, name: "ai-flow", workflows: ["d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/heads/main"],
      repos: ["d3mlabs/dev", "d3mlabs/retired"])
    plan = fleet_plan(groups: [agent_group])

    When
    deployer.converge!(plan, ui: @ui)
    first_pass = @github.writes.dup
    deployer.converge!(plan, ui: @ui)

    Then "the pin moved (visibility unnamed, so the selection stands), plans admitted, retired excluded; a second pass writes nothing"
    first_pass.map(&:first) == [:update_group, :select, :select]
    first_pass.first == [:update_group, ORG, @github.group(org: ORG, name: "ai-flow").id, nil, nil, [AGENT_PIN]]
    @github.selected(ORG, "ai-flow") == ["d3mlabs/dev", "d3mlabs/plans"]
    @github.writes == first_pass
  end

  test "a group open to every repo is created open with no selection to write; a named group the org lacks (no `workflows:`) is the refusal register makes" do
    Given
    open = PLAN::Group.new(id: id("d3mlabs:ue-hosted"), contract: Dev::RunnerGroupContract.new(name: "ue-hosted", visibility: "all", workflows: [AGENT_PIN]), repos: [])
    named = PLAN::Group.new(id: id("d3mlabs:settings-made"), contract: Dev::RunnerGroupContract.new(name: "settings-made"), repos: ["d3mlabs/dev"])

    When
    deployer.converge!(fleet_plan(groups: [open]), ui: @ui)
    refused = assert_raises(Dev::RunnerGroups::NoSuchGroupError) { deployer.converge!(fleet_plan(groups: [named]), ui: @ui) }

    Then
    @github.writes == [[:create_group, ORG, "ue-hosted", "all", [AGENT_PIN]]]
    refused.message.include?("no runner group named 'settings-made'")
  end

  test "a public repo into a group pinned to nothing is refused before any selection is written, as register refuses it" do
    Given
    @github.published("d3mlabs/dev")
    unpinned = PLAN::Group.new(id: id("d3mlabs:unpinned"), contract: Dev::RunnerGroupContract.new(name: "unpinned"), repos: ["d3mlabs/dev"])
    @github.holding_group(ORG, name: "unpinned")

    When
    deployer.converge!(fleet_plan(groups: [unpinned]), ui: @ui)

    Then
    raises Dev::RunnerGroups::UnpinnedGroupError
    @github.writes == []
  end

  test "GitHub refusing a write bubbles as the registry's error, the writes before it kept" do
    Given
    @github.refusing(:select_group_repositories!, Dev::RunnerRegistry::AmendError, "HTTP 403")

    When
    deployer.converge!(fleet_plan(groups: [agent_group]), ui: @ui)

    Then
    raises Dev::RunnerRegistry::AmendError
    @github.writes.map(&:first) == [:create_group]
  end

  test "preview reads each group as GitHub holds it against the plan and writes nothing: absent, drifted, as declared" do
    Given
    @github.holding_group(ORG, name: "ue-hosted", visibility: "all", workflows: [AGENT_PIN])
    @github.holding_group(ORG, name: "other", workflows: [AGENT_PIN], repos: ["d3mlabs/dev"])
    as_declared = PLAN::Group.new(id: id("d3mlabs:ue-hosted"), contract: Dev::RunnerGroupContract.new(name: "ue-hosted", visibility: "all", workflows: [AGENT_PIN]), repos: [])
    drifted = PLAN::Group.new(id: id("d3mlabs:other"), contract: Dev::RunnerGroupContract.new(name: "other", workflows: [AGENT_PIN]), repos: ["d3mlabs/plans"])

    When
    states = deployer.preview(fleet_plan(groups: [agent_group, drifted, as_declared]))

    Then
    states.map(&:to_s) == [
      "group d3mlabs:ai-flow: absent at d3mlabs — the deployer's: `dev deploy runners` at d3mlabs/fleet",
      "group d3mlabs:other: selection lacks d3mlabs/plans; selection has d3mlabs/dev — the deployer's: `dev deploy runners` at d3mlabs/fleet",
      "group d3mlabs:ue-hosted as declared",
    ]
    @github.writes == []
  end
end
