# typed: false
# frozen_string_literal: true

require "fileutils"
require "test_helper"
require "dev/agent/project_policy"
require "pathname"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class Dev::Agent::ProjectPolicyTest < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("project-policy-")
  end

  def teardown
    FileUtils.rm_rf(@tmp)
    super
  end
  test "the checkout's dev.yml `agent:` block: a model per verb, and the MCP servers the agent may be handed" do
    Given
    root = write_dev_yml(<<~YAML)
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
  end

  test "no dev.yml, or one without an `agent:` block, is the empty policy: no models, no servers" do
    Expect
    Dev::Agent::ProjectPolicy.load(Pathname(Dir.mktmpdir(nil, @tmp))) == Dev::Agent::ProjectPolicy::NONE
    Dev::Agent::ProjectPolicy.load(write_dev_yml("name: demo\n")) == Dev::Agent::ProjectPolicy::NONE
    Dev::Agent::ProjectPolicy.load(write_dev_yml("name: demo\nagent:\n  models:\n  mcp:\n")) == Dev::Agent::ProjectPolicy::NONE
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

  def write_dev_yml(content)
    root = Pathname(Dir.mktmpdir("agent-policy-", @tmp))
    (root / "dev.yml").write(content)
    root
  end
end
