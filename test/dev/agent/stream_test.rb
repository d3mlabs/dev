# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/agent/cli_error"
require "dev/agent/model_selection"
require "dev/agent/permission_policy"
require "dev/agent/run_result"
require "dev/agent/stream"
require "json"
require "stringio"

transform!(RSpock::AST::Transformation)
class Dev::Agent::StreamTest < Minitest::Test
  Source = Dev::Agent::ModelSelection::Source

  test "the JSON stream: one object per line, every one carrying the schema, each event's facts as named" do
    Given
    out = StringIO.new
    stream = Dev::Agent::JsonStream.new(out: out)

    When
    stream.start(provider: "acme", model: Dev::Agent::ModelSelection.new(id: "m", source: Source::Flag), resume: "s1")
    stream.update({ "sessionId" => "s1", "update" => { "sessionUpdate" => "agent_message_chunk" } })
    stream.decision(Dev::Agent::PermissionPolicy::Decision.new(kind: "edit", title: "Write", allowed: false))
    stream.resume(failure: Dev::Agent::CliError.new(name: "RetriableError", message: "x"), attempt: 2, backoff_seconds: 20)
    stream.notice("a fact")
    stream.finish(result(resumes: ["Error: RetriableError: x"]))
    events = out.string.lines.map { |line| JSON.parse(line) }

    Then
    events.all? { |event| event["schema"] == "dev.agent.stream/1" }
    events == [
      { "schema" => "dev.agent.stream/1", "event" => "start", "provider" => "acme", "model" => "m", "model_source" => "--model", "resume" => "s1" },
      { "schema" => "dev.agent.stream/1", "event" => "update", "update" => { "sessionId" => "s1", "update" => { "sessionUpdate" => "agent_message_chunk" } } },
      { "schema" => "dev.agent.stream/1", "event" => "decision", "kind" => "edit", "title" => "Write", "decision" => "reject" },
      { "schema" => "dev.agent.stream/1", "event" => "resume", "attempt" => 2, "error" => "Error: RetriableError: x", "backoff_seconds" => 20 },
      { "schema" => "dev.agent.stream/1", "event" => "notice", "text" => "a fact" },
      { "schema" => "dev.agent.stream/1", "event" => "end", "session" => "s1", "stop_reason" => "end_turn", "model" => "m", "resumes" => 1, "text" => "final" },
    ]
  end

  test "the text stream: progress lines on err, one line per tool call title (repeats folded), and the final text alone on out" do
    Given
    out = StringIO.new
    err = StringIO.new
    stream = Dev::Agent::TextStream.new(out: out, err: err)

    When
    stream.start(provider: "acme", model: Dev::Agent::ModelSelection.new(id: nil, source: Source::Provider), resume: nil)
    stream.update({ "update" => { "sessionUpdate" => "agent_message_chunk", "content" => { "text" => "chunk" } } })
    stream.update({ "update" => { "sessionUpdate" => "tool_call", "toolCallId" => "t1", "title" => "Read a.rb", "kind" => "read" } })
    stream.update({ "update" => { "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "title" => "Read a.rb" } })
    stream.update({ "update" => { "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "title" => "Read a.rb (done)" } })
    stream.update({ "update" => { "sessionUpdate" => "tool_call", "toolCallId" => "t2", "kind" => "execute" } })
    stream.update({ "update" => { "sessionUpdate" => "something_new" } })
    stream.decision(Dev::Agent::PermissionPolicy::Decision.new(kind: "", title: "Do", allowed: true))
    stream.resume(failure: Dev::Agent::CliError.new(name: "RetriableError", message: "x"), attempt: 1, backoff_seconds: 20)
    stream.notice("a fact")
    stream.finish(result)

    Then
    out.string == "final\n"
    err.string.lines.map(&:chomp) == [
      "dev agent: provider acme, model the provider's current model",
      "dev agent: → Read a.rb",
      "dev agent: → Read a.rb (done)",
      "dev agent: → execute",
      "dev agent: permission: allow tool (Do)",
      "dev agent: transport error (Error: RetriableError: x) — resuming the turn in-session (resume 1) in 20s",
      "dev agent: a fact",
      "dev agent: session s1, stop end_turn, model m, 0 resume(s)",
    ]
  end

  test "the text stream names the session resumed, and prints no final text when there is none" do
    Given
    out = StringIO.new
    err = StringIO.new
    stream = Dev::Agent::TextStream.new(out: out, err: err)

    When
    stream.start(provider: "acme", model: Dev::Agent::ModelSelection.new(id: "m", source: Source::Env), resume: "s0")
    stream.finish(result(text: ""))

    Then
    err.string.lines.first.chomp == "dev agent: provider acme, model m (DEV_AGENT_MODEL), resuming session s0"
    out.string == ""
  end

  private

  def result(text: "final", resumes: [])
    Dev::Agent::RunResult.new(session_id: "s1", stop_reason: "end_turn", text: text, model: "m", resumes: resumes)
  end
end
