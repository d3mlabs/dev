#!/usr/bin/env ruby
# typed: false
# frozen_string_literal: true

# The suite's ACP agent: a stdio JSON-RPC server answering the protocol
# from a recorded scenario, so Dev::Agent is exercised against a real
# process and a real transport without any vendor's CLI. The scenario
# (argv[0], a JSON file) says what the agent advertises at `initialize`
# and what each `session/prompt` turn does — stream chunks, ask a
# permission (with its own `options` list, else the *_once pair), send
# the client a `request` of any method, report `usage` updates (each a
# `used`/`size` pair), end on a stop reason, or drop
# the transport. `current_model` is the id `session/new` and `session/load`
# answer as the session's current model; without it none is answered.
# Every request it receives is appended to the record
# (argv[1]) as it came, so a test reads back what the client sent. A
# scenario with `exit_at_start` dies before speaking, printing `stderr`
# — the spawn that never opens.
require "json"

DEFAULT_PERMISSION_OPTIONS = [
  { "optionId" => "yes", "kind" => "allow_once", "name" => "Allow" },
  { "optionId" => "no", "kind" => "reject_once", "name" => "Reject" },
].freeze

scenario = JSON.parse(File.read(ARGV.fetch(0)))
record = File.open(ARGV.fetch(1), "a")
if scenario["exit_at_start"]
  $stderr.puts(scenario["stderr"]) if scenario["stderr"]
  exit!(scenario["exit_at_start"])
end
$stdout.sync = true
$stderr.puts(scenario["stderr"]) if scenario["stderr"]
$stdout.puts(scenario["noise"]) if scenario["noise"] # a line that is not the protocol, before it
turns = scenario.fetch("turns", []).dup
next_request_id = 100

send = ->(payload) { $stdout.puts(JSON.generate({ "jsonrpc" => "2.0" }.merge(payload))) }
reply = ->(id, result) { send.call("id" => id, "result" => result) }
notify = ->(session_id, update) { send.call("method" => "session/update", "params" => { "sessionId" => session_id, "update" => update }) }
# A request of the agent's own to the client: sent, then its answer read
# off stdin and recorded like every other line.
ask = lambda do |method, params|
  send.call("id" => (next_request_id += 1), "method" => method, "params" => params)
  answer_line = $stdin.gets
  exit!(4) unless answer_line # the client hung up instead of answering
  record.puts(answer_line)
  record.flush
  JSON.parse(answer_line)
end
models = { "availableModels" => scenario.fetch("models", []) }
models["currentModelId"] = scenario["current_model"] if scenario["current_model"]

while (line = $stdin.gets)
  record.puts(line)
  record.flush
  message = JSON.parse(line)
  next unless message["method"] # a response to a request of ours is read where it was asked for

  case message["method"]
  when "initialize"
    reply.call(message["id"], {
      "protocolVersion" => 1,
      "agentCapabilities" => { "loadSession" => scenario.fetch("load_session", false) },
      "authMethods" => scenario.fetch("auth_methods", []),
    })
  when "authenticate", "session/set_model"
    reply.call(message["id"], {})
  when "session/new"
    reply.call(message["id"], { "sessionId" => scenario.fetch("session_id", "sess-new"), "models" => models })
  when "session/load"
    reply.call(message["id"], { "models" => models })
  when "session/prompt"
    turn = turns.shift || { "stop" => "end_turn" }
    exit!(3) if turn["drop"]

    session_id = message.dig("params", "sessionId")
    ask.call(turn["request"], { "sessionId" => session_id }) if turn["request"]
    if (permission = turn["permission"])
      options = permission.fetch("options", DEFAULT_PERMISSION_OPTIONS)
      answer = ask.call("session/request_permission", {
        "sessionId" => session_id,
        "toolCall" => { "toolCallId" => "tc-1", "kind" => permission["kind"], "title" => permission["title"] },
        "options" => options,
      })
      chosen = options.find { |option| option["optionId"] == answer.dig("result", "outcome", "optionId") }
      allowed = chosen ? chosen["kind"].start_with?("allow") : false
      notify.call(session_id, { "sessionUpdate" => "tool_call", "toolCallId" => "tc-1", "title" => permission["title"], "kind" => permission["kind"],
                                "status" => allowed ? "completed" : "failed" })
    end
    turn.fetch("chunks", []).each do |text|
      notify.call(session_id, { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => text } })
    end
    turn.fetch("usage", []).each do |usage|
      notify.call(session_id, { "sessionUpdate" => "usage_update" }.merge(usage))
    end
    if (error = turn["error"])
      send.call("id" => message["id"], "error" => error) # the turn's answer is the error, after what it streamed
    else
      reply.call(message["id"], { "stopReason" => turn.fetch("stop", "end_turn") })
    end
  else
    send.call("id" => message["id"], "error" => { "code" => -32_601, "message" => "method not found: #{message["method"]}" })
  end
end
