# typed: strict
# frozen_string_literal: true

require_relative "cli_error"
require_relative "client"
require_relative "model_selection"
require_relative "permission_policy"
require_relative "provider"
require_relative "run_result"
require_relative "spawner"
require_relative "stream"

module Dev
  module Agent
    # One prompt run to completion over ACP against a provider: dev's policy
    # for how agents run on its hosts, around the Client's mechanics. The
    # provider's command is spawned in the checkout; the handshake runs;
    # the session opens (loaded, when resuming an agent that can); the
    # model is set when one is named; the prompt is one turn, and a turn
    # the CLI ends on its own transport error is resumed in-session after
    # a backoff, for as long as it keeps ending that way (ai-flow#225: the
    # process and the session outlive the error, so the work is picked up
    # where the transport dropped it). Permission requests are answered by
    # the PermissionPolicy; every event goes to the Stream.
    #
    # The verdict is the turn's: a completed turn whose text does not end
    # on a CLI error line is success; anything else raises, after the
    # stream has carried the end, so a caller reading the stream sees the
    # same facts the exception names.
    class Session
      extend T::Sig

      # The agent did not complete: a stop reason other than end_turn, or
      # a turn closed on the CLI's own error line.
      class RunFailedError < RuntimeError; end

      # The conversation broke before a verdict: a spawn that died before
      # it spoke, a JSON-RPC error, a stream ended mid-request.
      class TransportError < RuntimeError; end

      # The provider's executable is not on this machine's PATH; the
      # message carries the catalogue's install line.
      class ProviderMissingError < RuntimeError
        extend T::Sig

        # @param provider [Provider]
        sig { params(provider: Provider).void }
        def initialize(provider)
          super("agent provider '#{provider.name}' needs `#{provider.executable}` on PATH, which is missing — " \
            "install it: #{provider.install}")
        end
      end

      # The wait before each resume of a turn the CLI ended on a retriable
      # error. A run resumes as many times as the turn ends that way; the
      # caller's own timeout is the bound.
      RESUME_BACKOFF_SECONDS = 20

      # How many times in a row a `session/prompt` answered with a JSON-RPC
      # internal error is resumed before the run gives up. A CLI's
      # transport line is retried without bound because the channel is
      # what failed; an internal error may be the agent's answer to this
      # prompt every time, so it is bounded. A turn that completes resets
      # the count.
      INTERNAL_ERROR_RESUMES = 3

      # The wait as production takes it: Kernel#sleep. The one definition
      # every constructor defaulting a `sleeper:` refers to, so a test
      # injecting a recorder replaces one thing.
      DEFAULT_SLEEPER = T.let(->(seconds) { sleep(seconds) }, T.proc.params(seconds: Integer).void)

      # What separates one turn's text from the next in a run's final text.
      TURN_SEPARATOR = "\n\n"

      # @param provider [Provider] the agent to drive
      # @param stream [Stream] where the run's events go
      # @param permission_policy [PermissionPolicy]
      # @param spawner [Spawner] the process boundary
      # @param sleeper [#call] what waits before a resume — DEFAULT_SLEEPER, injectable for tests
      sig do
        params(
          provider: Provider,
          stream: Stream,
          permission_policy: PermissionPolicy,
          spawner: Spawner,
          sleeper: T.proc.params(seconds: Integer).void,
        ).void
      end
      def initialize(provider:, stream:, permission_policy:, spawner: Spawner.new, sleeper: DEFAULT_SLEEPER)
        @provider = provider
        @stream = stream
        @permission_policy = permission_policy
        @spawner = spawner
        @sleeper = sleeper
      end

      # @param prompt [String]
      # @param cwd [String] the checkout the agent works in
      # @param model [ModelSelection] the model as resolved
      # @param mcp_servers [Array<Hash>] ACP's `mcpServers` for the session
      # @param resume [String, nil] a session to load, when the agent can
      # @return [RunResult] a completed run
      # @raise [ProviderMissingError] the executable is not there
      # @raise [TransportError] the conversation broke
      # @raise [Client::UnknownModelError] the model is not the provider's
      # @raise [Client::ModelSelectionUnsupportedError] the provider sets no model
      # @raise [RunFailedError] the agent did not complete
      sig do
        params(
          prompt: String, cwd: String, model: ModelSelection, mcp_servers: T::Array[T::Hash[String, T.untyped]],
          resume: T.nilable(String),
        ).returns(RunResult)
      end
      def run(prompt:, cwd:, model:, mcp_servers: [], resume: nil)
        chunks = T.let([], T::Array[String])
        resumes = T.let([], T::Array[String])
        usage = T.let([], T::Array[Usage])
        opened = T.let(nil, T.nilable(Client::Opened))
        model_id = T.let(nil, T.nilable(String))
        stop_reason = T.let(nil, T.nilable(String))
        protocol_error = T.let(nil, T.nilable(Client::ProtocolError))

        exit = spawn(cwd) do |to_agent, from_agent|
          client = Client.new(
            input: from_agent, output: to_agent,
            on_update: ->(params) { collect(params, chunks, usage) },
            on_permission: ->(params) { decide(params) },
          )
          begin
            client.handshake
            opened = client.open_session(cwd: cwd, mcp_servers: mcp_servers, resume: resume)
            turn_prompt = (resume.nil? || opened.resumed) ? prompt : fallback_prompt(prompt, resume)
            # The model the run reports: the one selected, else the one the
            # agent opened the session as — the exact id, not "the default".
            model_id = model.id ? client.select_model(opened, method: @provider.set_model_method, model: T.must(model.id)) : opened.current_model_id
            stop_reason = run_turns(client, chunks, turn_prompt, resumes)
          rescue Client::ProtocolError => e
            # Captured, not raised: the transport closes and surfaces its
            # stderr before the failure story is told.
            protocol_error = e
          end
        end

        raise protocol_error if protocol_error.is_a?(Client::UnknownModelError) || protocol_error.is_a?(Client::ModelSelectionUnsupportedError)
        raise TransportError, transport_detail(protocol_error, exit) if protocol_error || opened.nil?

        result = RunResult.new(
          session_id: opened.session_id, stop_reason: stop_reason.to_s, text: chunks.join, model: model_id, resumes: resumes,
          usage: usage.last,
        )
        @stream.finish(result)
        verdict!(result, exit)
        result
      end

      private

      # @param cwd [String]
      # @param block [Proc] the client's conversation over the child's stdio
      # @return [Spawner::Exit]
      # @raise [ProviderMissingError]
      sig { params(cwd: String, block: T.proc.params(to_agent: IO, from_agent: IO).void).returns(Spawner::Exit) }
      def spawn(cwd, &block)
        @spawner.duplex(@provider.command, chdir: cwd, &block)
      rescue Errno::ENOENT
        raise ProviderMissingError, @provider
      end

      # @param params [Hash] a session/update's params
      # @param chunks [Array<String>] the run's text accumulator
      # @param usage [Array<Usage>] the run's usage reports, last one standing
      # @return [void]
      sig { params(params: T::Hash[String, T.untyped], chunks: T::Array[String], usage: T::Array[Usage]).void }
      def collect(params, chunks, usage)
        update = T.let(params["update"] || {}, T::Hash[String, T.untyped])
        case update["sessionUpdate"]
        when "agent_message_chunk"
          text = update.dig("content", "text").to_s
          chunks << text unless text.empty?
        when "usage_update"
          reported = Usage.from_update(update)
          usage << reported if reported
        end
        @stream.update(params)
      end

      # @param params [Hash] a session/request_permission's params
      # @return [Symbol] :allow or :reject
      sig { params(params: T::Hash[String, T.untyped]).returns(Symbol) }
      def decide(params)
        decision = @permission_policy.decide(params)
        @stream.decision(decision)
        decision.outcome
      end

      # The prompt's turns: the first, then a resume for every turn that
      # ends on the agent's side — a CLI transport line (ai-flow#225), for
      # as long as it keeps ending that way, or a JSON-RPC internal error
      # answering the prompt (dev#1161), INTERNAL_ERROR_RESUMES times in a
      # row at most. Either way the session is still open and the work is
      # picked up where it dropped. Any other ending is handed back for
      # the verdict.
      #
      # @param client [Client] the open session
      # @param chunks [Array<String>] the run's text accumulator
      # @param prompt [String] the first turn's prompt
      # @param resumes [Array<String>] the failures resumed from, appended to
      # @return [String] the last turn's stopReason
      # @raise [Client::ProtocolError] a turn broke the protocol; an internal
      #   error once more than INTERNAL_ERROR_RESUMES times in a row
      sig { params(client: Client, chunks: T::Array[String], prompt: String, resumes: T::Array[String]).returns(String) }
      def run_turns(client, chunks, prompt, resumes)
        turn_start = 0
        internal_errors = 0
        loop do
          stop_reason, rpc_error = attempt_turn(client, prompt)
          if rpc_error
            internal_errors += 1
            raise Client::ProtocolError, "#{rpc_error.message} — still after #{INTERNAL_ERROR_RESUMES} resumes in a row" if internal_errors > INTERNAL_ERROR_RESUMES

            failure = CliError.internal(rpc_error)
          else
            internal_errors = 0
            failure = stop_reason == Client::END_TURN ? CliError.ending(chunks.drop(turn_start).join) : nil
            return T.must(stop_reason) unless failure&.retriable?
          end

          resumes << failure.to_s
          @stream.resume(failure: failure, attempt: resumes.length, backoff_seconds: RESUME_BACKOFF_SECONDS)
          @sleeper.call(RESUME_BACKOFF_SECONDS)
          # Turns are paragraphs of the final text: the error line stays
          # where it fell, and the resumed turn's text does not run into it.
          chunks << TURN_SEPARATOR
          turn_start = chunks.length
          prompt = resume_prompt(failure)
        end
      end

      # One turn, with the one JSON-RPC error the caller resumes from
      # caught; every other protocol error propagates.
      #
      # @param client [Client]
      # @param prompt [String]
      # @return [Array(String, nil), Array(nil, Client::RpcError)] the stop
      #   reason, or the internal error the prompt was answered with
      sig { params(client: Client, prompt: String).returns([T.nilable(String), T.nilable(Client::RpcError)]) }
      def attempt_turn(client, prompt)
        [client.turn(prompt: prompt), nil]
      rescue Client::RpcError => e
        raise unless e.internal?

        [nil, e]
      end

      # @param failure [CliError] the line the previous turn ended on
      # @return [String] the prompt that resumes the work
      sig { params(failure: CliError).returns(String) }
      def resume_prompt(failure)
        <<~PROMPT
          Your previous turn ended on the agent CLI's own error, not on a decision of yours:

          #{failure}

          The workspace is as you left it. Continue the task from where you stopped; do not start over or redo work that is already on disk.
        PROMPT
      end

      # The prompt for a fresh session standing in for one the agent could
      # not load (`--resume` against an agent without `session/load`): the
      # conversation is gone, the checkout is not.
      #
      # @param prompt [String]
      # @param resume [String] the session that could not be loaded
      # @return [String]
      sig { params(prompt: String, resume: String).returns(String) }
      def fallback_prompt(prompt, resume)
        @stream.notice("session #{resume} could not be loaded (the agent does not load sessions) — a fresh session continues the work")
        <<~PROMPT
          A previous session (#{resume}) worked on the task below; its conversation could not be reloaded, but the workspace is as it left it. Continue from where it stopped; do not start over or redo work that is already on disk.

          #{prompt}
        PROMPT
      end

      # @param error [Client::ProtocolError, nil]
      # @param exit [Spawner::Exit]
      # @return [String] what broke, with the child's stderr and exit where there was any
      sig { params(error: T.nilable(Client::ProtocolError), exit: Spawner::Exit).returns(String) }
      def transport_detail(error, exit)
        [
          error ? error.message : "the agent opened no session",
          exit.stderr.strip.empty? ? nil : "stderr: #{exit.stderr.strip}",
          exit.exit_status.nil? ? nil : "exit #{exit.exit_status}",
        ].compact.join("; ")
      end

      # A completed turn is the success criterion; transport exit noise
      # after end_turn is not fatal. The CLI reports its own failure as
      # prose and still closes the turn, so the text is read for it.
      #
      # @param result [RunResult]
      # @param exit [Spawner::Exit]
      # @return [void]
      # @raise [RunFailedError]
      sig { params(result: RunResult, exit: Spawner::Exit).void }
      def verdict!(result, exit)
        unless result.completed?
          detail = exit.stderr.strip.empty? ? result.text.strip : exit.stderr.strip
          detail = "see the streamed agent log" if detail.empty?
          raise RunFailedError, "agent run failed (stop: #{result.stop_reason.empty? ? "none" : result.stop_reason}): #{detail}"
        end

        cli_error = CliError.ending(result.text)
        raise RunFailedError, "agent run failed: the agent CLI reported an error — #{cli_error}" if cli_error
      end
    end
  end
end
