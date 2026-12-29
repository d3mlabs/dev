# typed: false
# frozen_string_literal: true

require "dev/agent/provider"
require "dev/agent/stream"
require "fileutils"
require "json"
require "pathname"
require "tmpdir"

# The suite's ACP agent (test/fixtures/agent/acp_agent.rb) as a provider
# a test drives Dev::Agent against: a real child process speaking the
# protocol over stdio from a scenario the test writes, recording every
# request it receives. `provider` is the catalogue row for it; `requests`
# reads back what the client sent, by method.
module FixtureAcpAgent
  SCRIPT = Pathname(__dir__).join("..", "fixtures", "agent", "acp_agent.rb").expand_path

  # The record of a fixture run, by the files the agent reads and writes.
  class Agent
    attr_reader :provider, :dir

    def initialize(scenario, name: "fixture", install: "brew install fixture-agent", extensions: { "set_model" => "session/set_model" }, auth_env: nil)
      @dir = Pathname(Dir.mktmpdir("acp-agent-"))
      @record = @dir / "record.ndjson"
      @record.write("")
      (@dir / "scenario.json").write(JSON.generate(scenario))
      @provider = Dev::Agent::Provider.new(
        name: name, command: ["ruby", SCRIPT.to_s, (@dir / "scenario.json").to_s, @record.to_s], install: install,
        auth_env: auth_env, extensions: extensions,
      )
    end

    # Every JSON-RPC message the client sent, in order.
    def messages
      @record.read.lines.map { |line| JSON.parse(line) }
    end

    # The requests the client sent, by method name.
    def requests(method)
      messages.select { |message| message["method"] == method }
    end

    def methods_called
      messages.filter_map { |message| message["method"] }
    end

    # Remove the scenario and the record: the test that built the agent
    # calls this in its Cleanup.
    def remove
      FileUtils.rm_rf(@dir)
    end
  end

  # A Stream remembering every event as `[kind, payload]` rows.
  class RecordingStream
    include Dev::Agent::Stream

    attr_reader :events

    def initialize
      @events = []
    end

    def start(provider:, model:, resume:)
      @events << [:start, provider, model.id, resume]
    end

    def update(params)
      @events << [:update, params.dig("update", "sessionUpdate")]
    end

    def decision(decision)
      @events << [:decision, decision.kind, decision.word]
    end

    def resume(failure:, attempt:, backoff_seconds:)
      @events << [:resume, failure.to_s, attempt, backoff_seconds]
    end

    def notice(text)
      @events << [:notice, text]
    end

    def finish(result)
      @events << [:finish, result.stop_reason, result.text]
    end
  end

  def fixture_agent(scenario, **options)
    Agent.new(scenario, **options)
  end
end
