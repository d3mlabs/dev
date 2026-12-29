# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/agent/accessor"
require "dev/settings"
require "fileutils"
require "json"
require "pathname"
require "stringio"
require "support/fixture_acp_agent"
require "tmpdir"

# Dev::Agent::Accessor — `dev agent run` end to end over hermetic
# settings layers and the fixture agent declared as a custom provider.
transform!(RSpock::AST::Transformation)
class Dev::Agent::AccessorTest < Minitest::Test
  include FixtureAcpAgent

  test "a run in the terminal form: progress on err, the agent's final text alone on out, the result returned" do
    Given "the deployment naming the fixture provider; a checkout; a prompt file"
    agent = fixture_agent({ "turns" => [{ "permission" => { "kind" => "edit", "title" => "Write x" }, "chunks" => ["all done"] }] })
    layers = layers(system: provider_yaml(agent, extra: "agent.provider: fixture\n"))
    out = StringIO.new
    err = StringIO.new

    When
    result = accessor(layers).run(prompt_file(layers, "fix it"), cwd: checkout(layers, "name: demo\n").to_s, force: true, out: out, err: err)

    Then
    out.string == "all done\n"
    err.string.lines.map(&:chomp) == [
      "dev agent: provider fixture, model the provider's current model",
      "dev agent: permission: allow edit (Write x)",
      "dev agent: → Write x",
      "dev agent: session sess-new, stop end_turn, model unreported, 0 resume(s)",
    ]
    result.text == "all done"
    agent.requests("session/prompt").first["params"]["prompt"].first["text"] == "fix it"

    Cleanup
    agent.remove
    FileUtils.rm_rf(layers.dir)
  end

  test "--json: NDJSON on out, every line carrying the schema — start with the resolved model, the updates as sent, dev's decision, the end" do
    Given
    agent = fixture_agent({ "turns" => [{ "permission" => { "kind" => "read", "title" => "Read x" }, "chunks" => ["ok"] }] })
    layers = layers(system: provider_yaml(agent, extra: "agent.provider: fixture\nagent.models.default: org-model\n"))
    out = StringIO.new

    When
    accessor(layers).run(prompt_file(layers, "p"), cwd: checkout(layers, "name: demo\n").to_s, json: true, out: out, err: StringIO.new)
    events = out.string.lines.map { |line| JSON.parse(line) }

    Then
    events.all? { |event| event["schema"] == "dev.agent.stream/1" }
    events.map { |event| event["event"] } == %w[start decision update update end]
    events.first.slice("provider", "model", "model_source") == { "provider" => "fixture", "model" => "org-model", "model_source" => "agent.models.default" }
    events[1].slice("kind", "decision") == { "kind" => "read", "decision" => "allow" }
    events[2]["update"]["update"]["sessionUpdate"] == "tool_call"
    events.last.slice("stop_reason", "text", "model") == { "stop_reason" => "end_turn", "text" => "ok", "model" => "org-model" }
    agent.requests("session/set_model").first["params"]["modelId"] == "org-model"

    Cleanup
    agent.remove
    FileUtils.rm_rf(layers.dir)
  end

  test "the model comes from the one resolution: the checkout's `agent: models: <verb>` beats the deployment's default, the flag beats the project, the caller's verb picks its row" do
    Given
    agent = fixture_agent({})
    layers = layers(system: provider_yaml(agent, extra: "agent.provider: fixture\nagent.models.default: org-model\n"))
    cwd = checkout(layers, "name: demo\nagent:\n  models:\n    run: run-model\n    build-node: node-model\n").to_s
    prompt = prompt_file(layers, "p")

    When
    by_project = accessor(layers).run(prompt, cwd: cwd, out: StringIO.new, err: StringIO.new)
    by_flag = accessor(layers).run(prompt, cwd: cwd, model: "flag-model", out: StringIO.new, err: StringIO.new)
    by_caller = accessor(layers).run(prompt, cwd: cwd, caller_model: "caller-model", verb: "build-node", out: StringIO.new, err: StringIO.new)
    by_verb = accessor(layers).run(prompt, cwd: cwd, verb: "build-node", out: StringIO.new, err: StringIO.new)
    by_env = accessor(layers, environment: { "DEV_AGENT_MODEL" => "env-model" }).run(prompt, cwd: cwd, model: "flag-model", out: StringIO.new, err: StringIO.new)

    Then
    by_project.model == "run-model"
    by_flag.model == "flag-model"
    by_caller.model == "caller-model"
    by_verb.model == "node-model"
    by_env.model == "env-model"

    Cleanup
    agent.remove
    FileUtils.rm_rf(layers.dir)
  end

  test "a laptop whose provider differs from the deployment's passes the deployment's default over with a notice, and rides its own provider's default" do
    Given "the deployment names cursor with an org model; the user file names the fixture provider, whose row has a default"
    agent = fixture_agent({})
    layers = layers(
      system: "agent.provider: cursor\nagent.models.default: org-model\n",
      user: provider_yaml(agent, extra: "agent.provider: fixture\n", default_model: "own-default"),
    )
    err = StringIO.new

    When
    result = accessor(layers).run(prompt_file(layers, "p"), cwd: checkout(layers, "name: demo\n").to_s, out: StringIO.new, err: err)

    Then
    result.model == "own-default"
    err.string.include?("dev agent: agent.models.default (org-model) is a model of the deployment's provider (cursor); this machine's is fixture — using its default")

    Cleanup
    agent.remove
    FileUtils.rm_rf(layers.dir)
  end

  test "a default the user file sets is this machine's own and applies whatever the deployment's provider is" do
    Given
    agent = fixture_agent({})
    layers = layers(
      system: "agent.provider: cursor\n",
      user: provider_yaml(agent, extra: "agent.provider: fixture\nagent.models.default: my-model\n"),
    )

    When
    result = accessor(layers).run(prompt_file(layers, "p"), cwd: checkout(layers, "name: demo\n").to_s, out: StringIO.new, err: StringIO.new)

    Then
    result.model == "my-model"

    Cleanup
    agent.remove
    FileUtils.rm_rf(layers.dir)
  end

  test "the checkout's MCP allowlist rides session/new as mcpServers, with the env values from the process environment; no vendor subcommand runs" do
    Given
    agent = fixture_agent({})
    layers = layers(system: provider_yaml(agent, extra: "agent.provider: fixture\n"))
    cwd = checkout(layers, "name: demo\nagent:\n  mcp:\n    allow:\n      - name: gh\n        command: gh-mcp\n        args: [serve]\n        env: [GH_TOKEN, UNSET_VAR]\n")

    When
    accessor(layers, environment: { "GH_TOKEN" => "tok" }).run(prompt_file(layers, "p"), cwd: cwd.to_s, out: StringIO.new, err: StringIO.new)

    Then
    agent.requests("session/new").first["params"]["mcpServers"] == [
      { "name" => "gh", "command" => "gh-mcp", "args" => ["serve"], "env" => [{ "name" => "GH_TOKEN", "value" => "tok" }] },
    ]

    Cleanup
    agent.remove
    FileUtils.rm_rf(layers.dir)
  end

  test "--resume rides through: loaded when the agent can, a fresh session with a notice when it cannot" do
    Given
    loader = fixture_agent({ "load_session" => true })
    loaderless = fixture_agent({ "load_session" => false })
    loader_layers = layers(system: provider_yaml(loader, extra: "agent.provider: fixture\n"))
    loaderless_layers = layers(system: provider_yaml(loaderless, extra: "agent.provider: fixture\n"))
    cwd = Dir.mktmpdir("agent-cwd-")
    err = StringIO.new

    When
    loaded = accessor(loader_layers).run(prompt_file(loader_layers, "p"), cwd: cwd, resume: "sess-9", out: StringIO.new, err: StringIO.new)
    fresh = accessor(loaderless_layers).run(prompt_file(loaderless_layers, "p"), cwd: cwd, resume: "sess-9", out: StringIO.new, err: err)

    Then
    loaded.session_id == "sess-9"
    fresh.session_id == "sess-new"
    err.string.include?("resuming session sess-9")
    err.string.include?("session sess-9 could not be loaded")

    Cleanup
    loader.remove
    loaderless.remove
    FileUtils.rm_rf([loader_layers.dir, loaderless_layers.dir, cwd])
  end

  test "no provider configured refuses, naming the key, the ways to set it and the catalogue" do
    Given
    layers = layers()
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    accessor(layers).run(prompt_file(layers, "p"), cwd: cwd, out: StringIO.new, err: StringIO.new)

    Then
    error = raises Dev::Agent::Accessor::NoProviderError
    error.message.include?("agent.provider")
    error.message.include?("DEV_AGENT_PROVIDER")
    error.message.include?("cursor")

    Cleanup
    FileUtils.rm_rf([layers.dir, cwd])
  end

  test "a provider name outside the catalogue refuses as the catalogue's error" do
    Given
    layers = layers(system: "agent.provider: nope\n")
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    accessor(layers).run(prompt_file(layers, "p"), cwd: cwd, out: StringIO.new, err: StringIO.new)

    Then
    raises Dev::Agent::Catalogue::UnknownProviderError

    Cleanup
    FileUtils.rm_rf([layers.dir, cwd])
  end

  test "a configured provider whose command is not on PATH refuses with the catalogue's install line, before anything is spawned" do
    Given
    layers = layers(system: "agent.provider: ghost\nagent.providers:\n  ghost:\n    command: [ghost-agent, acp]\n    install: brew install ghost\n")
    bin = Dir.mktmpdir("agent-bin-")
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    accessor(layers, installation: Dev::Agent::Installation.new(path: bin))
      .run(prompt_file(layers, "p"), cwd: cwd, out: StringIO.new, err: StringIO.new)

    Then
    error = raises Dev::Agent::Session::ProviderMissingError
    error.message == "agent provider 'ghost' needs `ghost-agent` on PATH, which is missing — install it: brew install ghost"

    Cleanup
    FileUtils.rm_rf([layers.dir, bin, cwd])
  end

  # The Where table is evaluated at class load, so a cwd that must exist
  # is a lambda over a dir the test makes and removes.
  test "a missing or empty prompt file, or a cwd that is not a directory, is a usage error" do
    Given
    layers = layers(system: "agent.provider: cursor\n")
    dir = Dir.mktmpdir("agent-cwd-")

    When
    accessor(layers).run(prompt.call(self, layers), cwd: cwd.call(dir), out: StringIO.new, err: StringIO.new)

    Then
    error = raises Dev::Agent::Accessor::UsageError
    error.message.include?(mentions)

    Cleanup
    FileUtils.rm_rf([layers.dir, dir])

    Where
    prompt                                                    | cwd                                  | mentions
    ->(_test, _layers) { "/nonexistent/prompt.md" }           | ->(dir) { dir }                      | "no such prompt file"
    ->(test, layers) { test.send(:prompt_file, layers, " ") } | ->(dir) { dir }                      | "prompt file is empty"
    ->(test, layers) { test.send(:prompt_file, layers, "p") } | ->(_dir) { "/nonexistent/checkout" } | "no such directory"
  end

  test "configured_provider is nil on an unconfigured machine; the `agent.providers` rows of both layers join the catalogue" do
    Given
    agent = fixture_agent({})
    unconfigured = layers()
    by_user = layers(user: provider_yaml(agent, extra: "agent.provider: fixture\n"))
    by_system = layers(system: "agent.provider: cursor\n")

    Expect
    accessor(unconfigured).configured_provider.nil?
    accessor(by_user).configured_provider == agent.provider
    accessor(by_system).configured_provider.name == "cursor"

    Cleanup
    agent.remove
    FileUtils.rm_rf([unconfigured.dir, by_user.dir, by_system.dir])
  end

  private

  Layers = Struct.new(:dir, :settings, keyword_init: true)

  # Hermetic settings: the two files under one tmp dir, nothing from the
  # machine.
  def layers(system: nil, user: nil)
    dir = Pathname(Dir.mktmpdir("agent-accessor-"))
    (dir / "system").mkpath
    (dir / "user").mkpath
    (dir / "system" / "config.yml").write(system) if system
    (dir / "user" / "config.yml").write(user) if user
    settings = Dev::Settings.new(config_path: (dir / "user" / "config.yml").to_s, system_config_path: (dir / "system" / "config.yml").to_s)
    Layers.new(dir: dir, settings: settings)
  end

  # The fixture agent as a custom `agent.providers` row, plus any other keys.
  def provider_yaml(agent, extra: "", default_model: nil)
    row = {
      "command" => agent.provider.command, "install" => agent.provider.install, "extensions" => agent.provider.extensions,
      "default_model" => default_model,
    }.compact
    extra + { "agent.providers" => { agent.provider.name => row } }.to_yaml.sub(/\A---\n/, "")
  end

  def accessor(layers, environment: {}, installation: Dev::Agent::Installation.new)
    Dev::Agent::Accessor.new(settings: layers.settings, installation: installation, sleeper: ->(_seconds) {}, environment: environment)
  end

  def prompt_file(layers, text)
    path = layers.dir / "prompt-#{rand(1 << 32)}.md"
    path.write(text)
    path.to_s
  end

  def checkout(layers, dev_yml)
    root = layers.dir / "checkout-#{rand(1 << 32)}"
    root.mkpath
    (root / "dev.yml").write(dev_yml)
    root
  end
end
