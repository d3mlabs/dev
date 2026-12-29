# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/agent/project_policy"
require "fileutils"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Agent::ProjectPolicyTest < Minitest::Test
  test "the checkout's dev.yml `agent:` block: a model per verb, and the MCP servers the agent may be handed" do
    Given
    root = Pathname(Dir.mktmpdir("agent-policy-"))
    write_dev_yml(root, <<~YAML)
      name: demo
      agent:
        models:
          run: big-model
          build-node: small-model
        mcp:
          allow:
            - name: github
              command: gh-mcp
              args: [serve, --stdio]
              env: [GH_TOKEN]
            - name: fs
              command: fs-mcp
    YAML

    When
    policy = Dev::Agent::ProjectPolicy.load(root)

    Then
    policy.model_for("run") == "big-model"
    policy.model_for("build-node") == "small-model"
    policy.model_for("other").nil?
    policy.mcp_allow.map(&:name) == %w[github fs]
    policy.mcp_allow.first == Dev::Agent::McpServer.new(name: "github", command: "gh-mcp", args: ["serve", "--stdio"], env: ["GH_TOKEN"])
    policy.mcp_allow.last.args == []

    Cleanup
    FileUtils.rm_rf(root)
  end

  test "no dev.yml, or one without an `agent:` block, is the empty policy: no models, no servers" do
    Given
    bare = Pathname(Dir.mktmpdir("agent-policy-"))
    without_block = Pathname(Dir.mktmpdir("agent-policy-"))
    empty_block = Pathname(Dir.mktmpdir("agent-policy-"))

    Expect
    Dev::Agent::ProjectPolicy.load(bare) == Dev::Agent::ProjectPolicy::NONE
    Dev::Agent::ProjectPolicy.load(write_dev_yml(without_block, "name: demo\n")) == Dev::Agent::ProjectPolicy::NONE
    Dev::Agent::ProjectPolicy.load(write_dev_yml(empty_block, "name: demo\nagent:\n  models:\n  mcp:\n")) == Dev::Agent::ProjectPolicy::NONE

    Cleanup
    FileUtils.rm_rf([bare, without_block, empty_block])
  end

  test "a block of the wrong shape refuses, naming the key" do
    When
    Dev::Agent::ProjectPolicy.parse(raw)

    Then
    error = raises Dev::Agent::ProjectPolicy::MalformedPolicyError
    error.message.include?(mentions)

    Where
    raw                                          | mentions
    "cursor"                                     | "agent:"
    { "models" => ["a"] }                        | "models:"
    { "models" => { "run" => "" } }              | "run:"
    { "mcp" => ["x"] }                           | "mcp:"
    { "mcp" => { "allow" => { "name" => "x" } } } | "allow:"
  end

  test "a server entry of the wrong shape refuses as the server's error" do
    When
    Dev::Agent::ProjectPolicy.parse({ "mcp" => { "allow" => [raw] } })

    Then
    error = raises Dev::Agent::McpServer::MalformedServerError
    error.message.include?(mentions)

    Where
    raw                                               | mentions
    "gh"                                              | "name:"
    { "command" => "x" }                              | "name:"
    { "name" => "gh" }                                | "command:"
    { "name" => "gh", "command" => "x", "args" => "a" } | "args:"
    { "name" => "gh", "command" => "x", "env" => [1] } | "env:"
  end

  test "to_acp carries the env *values* from the environment it is given, skipping variables that are not set there" do
    Given
    server = Dev::Agent::McpServer.new(name: "gh", command: "gh-mcp", args: ["serve"], env: %w[GH_TOKEN MISSING])

    Expect
    server.to_acp({ "GH_TOKEN" => "tok" }) == {
      "name" => "gh", "command" => "gh-mcp", "args" => ["serve"], "env" => [{ "name" => "GH_TOKEN", "value" => "tok" }],
    }
  end

  private

  # A dev.yml of the given content under the caller's checkout root.
  def write_dev_yml(root, content)
    (root / "dev.yml").write(content)
    root
  end
end
