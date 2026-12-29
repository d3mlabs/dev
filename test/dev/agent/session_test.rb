# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/agent/model_selection"
require "dev/agent/permission_policy"
require "dev/agent/session"
require "fileutils"
require "support/fixture_acp_agent"
require "tmpdir"

# Dev::Agent::Session and the Client under it, against the suite's ACP
# agent: a real process, a real transport, the protocol as recorded
# scenarios answer it.
transform!(RSpock::AST::Transformation)
class Dev::Agent::SessionTest < Minitest::Test
  include FixtureAcpAgent

  Source = Dev::Agent::ModelSelection::Source

  test "the handshake, the session, the model, the turn: initialize, authenticate when advertised, session/new with the MCP allowlist, set_model, prompt — and the final text" do
    Given "an agent advertising an auth method and a model catalogue; a turn streaming two chunks"
    scenario = {
      "auth_methods" => [{ "id" => "api-key", "name" => "API key" }],
      "models" => [{ "modelId" => "acme-large-v2", "name" => "Acme Large" }, { "modelId" => "acme-mini", "name" => "Acme Mini" }],
      "turns" => [{ "chunks" => ["hello ", "world"], "stop" => "end_turn" }],
    }
    agent = fixture_agent(scenario)
    stream = RecordingStream.new
    cwd = Dir.mktmpdir("agent-cwd-")
    mcp = [{ "name" => "gh", "command" => "gh-mcp", "args" => [], "env" => [] }]

    When
    result = session(agent, stream).run(prompt: "do it", cwd: cwd, model: model("Acme Large", Source::Flag), mcp_servers: mcp)

    Then "the conversation in order, the model resolved by name to its id, the text whole"
    agent.methods_called == %w[initialize authenticate session/new session/set_model session/prompt]
    agent.requests("authenticate").first["params"] == { "methodId" => "api-key" }
    agent.requests("session/new").first["params"] == { "cwd" => cwd, "mcpServers" => mcp }
    agent.requests("session/set_model").first["params"] == { "sessionId" => "sess-new", "modelId" => "acme-large-v2" }
    agent.requests("session/prompt").first["params"]["prompt"] == [{ "type" => "text", "text" => "do it" }]
    agent.requests("initialize").first["params"]["clientInfo"]["name"] == "dev"
    result.completed?
    result.session_id == "sess-new"
    result.text == "hello world"
    result.model == "acme-large-v2"
    result.resumes == []
    stream.events == [[:update, "agent_message_chunk"], [:update, "agent_message_chunk"], [:finish, "end_turn", "hello world"]]

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "the last usage_update the agent reports is the run's usage; a malformed one is skipped; none leaves it nil" do
    Given
    agent = fixture_agent({ "turns" => [{ "chunks" => ["ok"], "usage" => updates }] })
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    result = session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    result.usage&.to_s == label
    result.usage_label == (label || "token usage not reported")

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)

    Where
    updates                                                                   | label
    []                                                                        | nil
    [{ "used" => 1000, "size" => 200_000 }]                                   | "1000/200000 tokens"
    [{ "used" => 1000, "size" => 200_000 }, { "used" => 53_000, "size" => 200_000 }] | "53000/200000 tokens"
    [{ "used" => 1000, "size" => 200_000 }, { "used" => "lots" }] | "1000/200000 tokens"
  end

  test "an agent advertising no auth method is not authenticated, and no model named sets none" do
    Given
    agent = fixture_agent({ "turns" => [{ "chunks" => ["ok"] }] })
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    result = session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    agent.methods_called == %w[initialize session/new session/prompt]
    result.model.nil?
    result.text == "ok"

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "no model named: the run's model is the one session/new answers as current (#{current.inspect}); a model named wins over it" do
    Given
    scenario = { "models" => [{ "modelId" => "acme-large-v2", "name" => "Acme Large" }], "turns" => [{ "chunks" => ["ok"] }] }
    scenario["current_model"] = current if current
    by_default = fixture_agent(scenario)
    by_flag = fixture_agent(scenario)
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    unnamed = session(by_default, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))
    named = session(by_flag, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model("Acme Large", Source::Flag))

    Then
    unnamed.model == current
    by_default.requests("session/set_model").empty?
    named.model == "acme-large-v2"

    Cleanup
    by_default.remove
    by_flag.remove
    FileUtils.rm_rf(cwd)

    Where
    current
    "acme-mini[effort=high]"
    nil
  end

  test "a permission request is decided by tool kind and --force: read-only kinds pass, an edit is rejected unless forced, and the stream carries the decision" do
    Given
    agent = fixture_agent({ "turns" => [{ "permission" => { "kind" => kind, "title" => "Tool" }, "chunks" => ["done"] }] })
    stream = RecordingStream.new
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, stream, force: force).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then "the answer the agent received, and the decision event before the tool's update"
    agent.messages.find { |message| message["id"] == 101 }["result"] == { "outcome" => { "outcome" => "selected", "optionId" => option } }
    stream.events.first == [:decision, kind, word]

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)

    Where
    kind   | force | option | word
    "read" | false | "yes"  | "allow"
    "edit" | false | "no"   | "reject"
    "edit" | true  | "yes"  | "allow"
  end

  test "the option answering a decision is the *_once kind when offered, else any of the decision's kind — a widening is never persisted by choice" do
    Given "a permission request offering only the persistent kinds"
    options = [{ "optionId" => "always", "kind" => "allow_always", "name" => "Always" }, { "optionId" => "never", "kind" => "reject_always", "name" => "Never" }]
    agent = fixture_agent({ "turns" => [{ "permission" => { "kind" => kind, "title" => "Tool", "options" => options }, "chunks" => ["done"] }] })
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    agent.messages.find { |message| message["id"] == 101 }["result"] == { "outcome" => { "outcome" => "selected", "optionId" => option } }

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)

    Where
    kind   | option
    "read" | "always"
    "edit" | "never"
  end

  test "a permission request offering no option of the decision's kind breaks the protocol: the transport error names the missing kind" do
    Given "a request offering only a rejection, for a tool kind the policy allows"
    options = [{ "optionId" => "no", "kind" => "reject_once", "name" => "Reject" }]
    agent = fixture_agent({ "turns" => [{ "permission" => { "kind" => "read", "title" => "Tool", "options" => options } }] })
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    error = raises Dev::Agent::Session::TransportError
    error.message.include?("permission request offered no allow option")

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "a request of the agent's own that is not a permission (an fs read — declined at initialize) is answered method-not-found, and the turn goes on" do
    Given
    agent = fixture_agent({ "turns" => [{ "request" => "fs/read_text_file", "chunks" => ["done"] }] })
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    result = session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    agent.messages.find { |message| message["id"] == 101 }["error"] == { "code" => -32_601, "message" => "method not supported: fs/read_text_file" }
    result.text == "done"

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "a turn the CLI ends on its own retriable error is resumed in-session after the backoff, as often as it keeps ending that way; the text keeps every turn" do
    Given "two turns ending on the CLI's transport error, then one that completes"
    turns = [
      { "chunks" => ["first\n", "Error: RetriableError: stream closed"] },
      { "chunks" => ["Error: RetriableError: again"] },
      { "chunks" => ["finished"] },
    ]
    agent = fixture_agent({ "turns" => turns })
    stream = RecordingStream.new
    slept = []
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    result = session(agent, stream, sleeper: ->(seconds) { slept << seconds }).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then "three prompts on one session, two waits, the resume prompt naming the error, the text as paragraphs"
    agent.requests("session/prompt").size == 3
    agent.requests("session/new").size == 1
    agent.requests("session/prompt")[1]["params"]["prompt"].first["text"].include?("Error: RetriableError: stream closed")
    slept == [20, 20]
    result.resumes == ["Error: RetriableError: stream closed", "Error: RetriableError: again"]
    result.text == "first\nError: RetriableError: stream closed\n\nError: RetriableError: again\n\nfinished"
    result.completed?
    stream.events.select { |event| event.first == :resume } == [
      [:resume, "Error: RetriableError: stream closed", 1, 20], [:resume, "Error: RetriableError: again", 2, 20],
    ]

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  # dev#1161's pass: an hour in, the agent answered session/prompt with a
  # JSON-RPC internal error and the run raised. The session is still open
  # when that answer comes, so it is resumed like a CLI transport line —
  # bounded, since an internal error may be the agent's answer every time.
  test "a session/prompt the agent answers with a JSON-RPC internal error is resumed in-session after the backoff; the text keeps the turns that completed" do
    Given "a first turn that streams then ends on the internal error, a second that completes"
    turns = [
      { "chunks" => ["first\n"], "error" => { "code" => -32_603, "message" => "Internal error" } },
      { "chunks" => ["finished"] },
    ]
    agent = fixture_agent({ "turns" => turns })
    stream = RecordingStream.new
    slept = []
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    result = session(agent, stream, sleeper: ->(seconds) { slept << seconds }).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then "two prompts on one session, one wait, the resume prompt naming the error, the turn recorded as a resume"
    agent.requests("session/prompt").size == 2
    agent.requests("session/new").size == 1
    agent.requests("session/prompt")[1]["params"]["prompt"].first["text"].include?("Error: InternalError: session/prompt: Internal error (code -32603)")
    slept == [20]
    result.resumes == ["Error: InternalError: session/prompt: Internal error (code -32603)"]
    result.text == "first\n\n\nfinished"
    result.completed?
    stream.events.select { |event| event.first == :resume } == [[:resume, "Error: InternalError: session/prompt: Internal error (code -32603)", 1, 20]]

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "an internal error answered more than INTERNAL_ERROR_RESUMES times in a row is the transport's failure naming it; the count resets on a turn that completes" do
    Given "four internal errors in a row after one completed turn that ended on a retriable line"
    internal = { "error" => { "code" => -32_603, "message" => "Internal error" } }
    agent = fixture_agent({ "turns" => [{ "chunks" => ["Error: RetriableError: blip"] }, internal, internal, internal, internal] })
    slept = []
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, RecordingStream.new, sleeper: ->(seconds) { slept << seconds }).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then "the retriable line and three internal errors were resumed, the fourth raises"
    error = raises Dev::Agent::Session::TransportError
    error.message.include?("session/prompt: Internal error (code -32603)")
    error.message.include?("after #{Dev::Agent::Session::INTERNAL_ERROR_RESUMES} resumes")
    agent.requests("session/prompt").size == 5
    slept.size == 4

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "a JSON-RPC error on session/prompt that is not the internal error is not resumed" do
    Given
    agent = fixture_agent({ "turns" => [{ "error" => { "code" => -32_602, "message" => "Invalid params" } }] })
    slept = []
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, RecordingStream.new, sleeper: ->(seconds) { slept << seconds }).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    error = raises Dev::Agent::Session::TransportError
    error.message.include?("Invalid params (code -32602)")
    slept.empty?
    agent.requests("session/prompt").size == 1

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "a turn ending on a CLI error that is not retriable is the agent's failure: the stream carries the end, then the run raises" do
    Given
    agent = fixture_agent({ "turns" => [{ "chunks" => ["Error: AuthError: bad key"] }] })
    stream = RecordingStream.new
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, stream).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    error = raises Dev::Agent::Session::RunFailedError
    error.message.include?("Error: AuthError: bad key")
    stream.events.last == [:finish, "end_turn", "Error: AuthError: bad key"]

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "a stop reason other than end_turn is a failure naming it" do
    Given
    agent = fixture_agent({ "turns" => [{ "chunks" => ["partial"], "stop" => "max_tokens" }] })
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    error = raises Dev::Agent::Session::RunFailedError
    error.message.include?("stop: max_tokens")
    error.message.include?("partial")

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "the agent dropping the transport mid-turn is a transport error quoting its stderr and exit" do
    Given "an agent that dies inside the prompt"
    agent = fixture_agent({ "stderr" => "segfault-ish", "turns" => [{ "drop" => true }] })
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    error = raises Dev::Agent::Session::TransportError
    error.message.include?("agent ended the stream during session/prompt")
    error.message.include?("stderr: segfault-ish")
    error.message.include?("exit 3")

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "an agent that dies before speaking the protocol: the transport error quotes what it printed" do
    Given
    agent = fixture_agent({ "exit_at_start" => 2, "stderr" => "no API key" })
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    error = raises Dev::Agent::Session::TransportError
    error.message.include?("during initialize")
    error.message.include?("stderr: no API key")
    error.message.include?("exit 2")

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "protocol noise before the protocol — a banner on stdout, or JSON that is no message — is skipped" do
    Given
    agent = fixture_agent({ "noise" => noise, "turns" => [{ "chunks" => ["ok"] }] })
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    result = session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    result.text == "ok"

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)

    Where
    noise              | shape
    "Welcome to Acme!" | "a banner"
    "[\"banner\"]"     | "JSON that is no message"
  end

  test "the noise is quoted when the stream then ends: the transport error says what the agent printed" do
    Given "a banner, then a turn that drops the transport"
    agent = fixture_agent({ "noise" => noise, "turns" => [{ "drop" => true }] })
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    error = raises Dev::Agent::Session::TransportError
    error.message.include?("agent ended the stream during session/prompt; it printed: #{noise}")

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)

    Where
    noise              | shape
    "Welcome to Acme!" | "a banner"
    "[\"banner\"]"     | "JSON that is no message"
  end

  test "--resume against an agent that loads sessions: session/load, the prompt as given, the session id kept" do
    Given
    agent = fixture_agent({ "load_session" => true, "turns" => [{ "chunks" => ["continued"] }] })
    stream = RecordingStream.new
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    result = session(agent, stream).run(prompt: "go on", cwd: cwd, model: model(nil, Source::Provider), resume: "sess-old")

    Then
    agent.methods_called == %w[initialize session/load session/prompt]
    agent.requests("session/load").first["params"]["sessionId"] == "sess-old"
    agent.requests("session/prompt").first["params"]["prompt"].first["text"] == "go on"
    result.session_id == "sess-old"
    stream.events.none? { |event| event.first == :notice }

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "--resume against an agent without session/load: a fresh session, a notice, and a prompt that tells the agent what it is continuing" do
    Given
    agent = fixture_agent({ "load_session" => false, "turns" => [{ "chunks" => ["continued"] }] })
    stream = RecordingStream.new
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    result = session(agent, stream).run(prompt: "go on", cwd: cwd, model: model(nil, Source::Provider), resume: "sess-old")

    Then
    agent.methods_called == %w[initialize session/new session/prompt]
    prompt = agent.requests("session/prompt").first["params"]["prompt"].first["text"]
    prompt.include?("sess-old")
    prompt.include?("go on")
    result.session_id == "sess-new"
    stream.events.first == [:notice, "session sess-old could not be loaded (the agent does not load sessions) — a fresh session continues the work"]

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "a model the agent's catalogue does not hold fails loudly, listing what it offers; an ambiguous prefix too" do
    Given
    agent = fixture_agent({ "models" => [{ "modelId" => "a-1", "name" => "Acme One" }, { "modelId" => "a-2", "name" => "Acme Two" }] })
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model(asked, Source::Flag))

    Then
    error = raises Dev::Agent::Client::UnknownModelError
    error.message.include?(detail)
    error.message.include?("Acme One (a-1), Acme Two (a-2)")
    agent.requests("session/prompt").empty?

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)

    Where
    asked    | detail
    "nope"   | "not in the agent's catalogue"
    "Acme"   | "ambiguous (Acme One, Acme Two)"
  end

  test "a unique name prefix resolves; an agent listing no models takes the id as typed" do
    Given
    listing = fixture_agent({ "models" => [{ "modelId" => "a-1", "name" => "Acme One" }, { "modelId" => "b-1", "name" => "Beta" }] })
    listless = fixture_agent({})
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    by_prefix = session(listing, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model("Bet", Source::Flag))
    as_typed = session(listless, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model("whatever", Source::Flag))

    Then
    by_prefix.model == "b-1"
    as_typed.model == "whatever"

    Cleanup
    listing.remove
    listless.remove
    FileUtils.rm_rf(cwd)
  end

  test "a model named for a provider whose catalogue row has no set_model method is refused before the prompt" do
    Given
    agent = fixture_agent({}, extensions: {})
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    session(agent, RecordingStream.new).run(prompt: "p", cwd: cwd, model: model("m", Source::Flag))

    Then
    raises Dev::Agent::Client::ModelSelectionUnsupportedError
    agent.requests("session/prompt").empty?

    Cleanup
    agent.remove
    FileUtils.rm_rf(cwd)
  end

  test "a provider whose command is not on this machine refuses with the catalogue's install line" do
    Given
    provider = Dev::Agent::Provider.new(name: "ghost", command: ["no-such-agent-cli-xyz", "acp"], install: "brew install ghost")
    cwd = Dir.mktmpdir("agent-cwd-")

    When
    Dev::Agent::Session.new(provider: provider, stream: RecordingStream.new, permission_policy: Dev::Agent::PermissionPolicy.new(force: false))
      .run(prompt: "p", cwd: cwd, model: model(nil, Source::Provider))

    Then
    error = raises Dev::Agent::Session::ProviderMissingError
    error.message == "agent provider 'ghost' needs `no-such-agent-cli-xyz` on PATH, which is missing — install it: brew install ghost"

    Cleanup
    FileUtils.rm_rf(cwd)
  end

  private

  def session(agent, stream, force: false, sleeper: ->(_seconds) {})
    Dev::Agent::Session.new(
      provider: agent.provider, stream: stream, permission_policy: Dev::Agent::PermissionPolicy.new(force: force), sleeper: sleeper,
    )
  end

  def model(id, source)
    Dev::Agent::ModelSelection.new(id: id, source: source)
  end
end
