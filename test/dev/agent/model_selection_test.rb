# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/agent/model_selection"

transform!(RSpock::AST::Transformation)
class Dev::Agent::ModelSelectionTest < Minitest::Test
  Source = Dev::Agent::ModelSelection::Source

  test "the precedence, highest first: DEV_AGENT_MODEL, --model, the caller's, the project's, the deployment's, the provider's default" do
    When
    selection = Dev::Agent::ModelSelection.resolve(
      flag: flag, caller: caller, project: project, deployment: deployment, provider_default: provider_default,
      provider_is_deployments: true, provider_name: "cursor", env: env,
    )

    Then
    [selection.id, selection.source, selection.notice] == [id, source, nil]

    Where
    env                              | flag | caller | project | deployment | provider_default | id     | source
    { "DEV_AGENT_MODEL" => "e" }     | "f"  | "c"    | "p"     | "d"        | "v"              | "e"    | Source::Env
    {}                               | "f"  | "c"    | "p"     | "d"        | "v"              | "f"    | Source::Flag
    {}                               | nil  | "c"    | "p"     | "d"        | "v"              | "c"    | Source::Caller
    {}                               | nil  | nil    | "p"     | "d"        | "v"              | "p"    | Source::Project
    {}                               | nil  | nil    | nil     | "d"        | "v"              | "d"    | Source::Deployment
    {}                               | nil  | nil    | nil     | nil        | "v"              | "v"    | Source::Provider
    {}                               | nil  | nil    | nil     | nil        | nil              | nil    | Source::Provider
    { "DEV_AGENT_MODEL" => "  " }    | " "  | nil    | nil     | nil        | nil              | nil    | Source::Provider
  end

  test "the deployment's default is a model of the deployment's provider: a machine whose provider differs falls to its own default, with a notice" do
    When
    selection = Dev::Agent::ModelSelection.resolve(
      flag: nil, caller: nil, project: nil, deployment: "org-model", provider_default: "own",
      provider_is_deployments: false, provider_name: "codex", deployment_provider: "cursor", env: {},
    )

    Then
    selection.id == "own"
    selection.source == Source::Provider
    selection.notice == "agent.models.default (org-model) is a model of the deployment's provider (cursor); this machine's is codex — using its default"
  end

  test "the label names the id and its source, or that the provider's current model runs" do
    Expect
    Dev::Agent::ModelSelection.new(id: "m", source: Source::Flag).label == "m (--model)"
    Dev::Agent::ModelSelection.new(id: nil, source: Source::Provider).label == "the provider's current model"
  end

  test "two selections are the same selection exactly when their id, source and notice are" do
    Expect
    assert_value_semantics Dev::Agent::ModelSelection.new(id: "m", source: Source::Flag, notice: "n"),
      equal_to: Dev::Agent::ModelSelection.new(id: "m", source: Source::Flag, notice: "n"),
      unequal_to: [
        Dev::Agent::ModelSelection.new(id: "other", source: Source::Flag, notice: "n"),
        Dev::Agent::ModelSelection.new(id: "m", source: Source::Caller, notice: "n"),
        Dev::Agent::ModelSelection.new(id: "m", source: Source::Flag),
      ]
  end
end
