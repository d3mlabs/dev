# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/agent/provider"

transform!(RSpock::AST::Transformation)
class Dev::Agent::ProviderTest < Minitest::Test
  test "a full row parses into its parts: command, auth env, install line, default model, extensions" do
    Given
    raw = {
      "command" => ["acme-agent", "acp"], "auth" => { "env" => "ACME_API_KEY" }, "install" => "brew install acme-agent",
      "default_model" => "acme-large", "extensions" => { "set_model" => "session/set_model" },
    }

    When
    provider = Dev::Agent::Provider.parse("acme", raw)

    Then
    provider.name == "acme"
    provider.command == ["acme-agent", "acp"]
    provider.executable == "acme-agent"
    provider.auth_env == "ACME_API_KEY"
    provider.install == "brew install acme-agent"
    provider.default_model == "acme-large"
    provider.set_model_method == "session/set_model"
  end

  test "the optional parts default: no auth (the CLI keeps its own login), no default model, no extensions (no set_model)" do
    When
    provider = Dev::Agent::Provider.parse("bare", { "command" => ["bare"], "install" => "npm i -g bare", "auth" => { "env" => nil } })

    Then
    provider.auth_env.nil?
    provider.default_model.nil?
    provider.extensions == {}
    provider.set_model_method.nil?
  end

  test "a row that is not a provider refuses, naming the row and the key" do
    When
    Dev::Agent::Provider.parse("bad", raw)

    Then
    error = raises Dev::Agent::Provider::MalformedProviderError
    error.message.include?("'bad'")
    error.message.include?(mentions)

    Where
    raw                                                                                 | mentions
    "not a mapping"                                                                     | "not a mapping"
    { "install" => "x" }                                                                | "command"
    { "command" => "acme acp", "install" => "x" }                                       | "command"
    { "command" => [], "install" => "x" }                                               | "command"
    { "command" => ["acme"] }                                                           | "install"
    { "command" => ["acme"], "install" => "  " }                                        | "install"
    { "command" => ["acme"], "install" => "x", "auth" => "ACME" }                       | "auth"
    { "command" => ["acme"], "install" => "x", "extensions" => ["set_model"] }          | "extensions"
    { "command" => ["acme"], "install" => "x", "extensions" => { "set_model" => nil } } | "set_model"
    { "command" => ["acme"], "install" => "x", "default_model" => 3 }                   | "default_model"
  end

  test "providers are values: the same row parses equal" do
    Given
    raw = { "command" => ["acme"], "install" => "x" }

    Expect
    Dev::Agent::Provider.parse("a", raw) == Dev::Agent::Provider.parse("a", raw)
    Dev::Agent::Provider.parse("a", raw) != Dev::Agent::Provider.parse("b", raw)
  end
end
