# typed: strict
# frozen_string_literal: true

require "json"
require_relative "../version"

module Dev
  module Agent
    # dev's Agent Client Protocol client: JSON-RPC 2.0 over an agent
    # process's stdio, newline-delimited. Dependency-free by design — the
    # usage is strictly sequential (each request awaits its response;
    # notifications and agent-initiated requests dispatch inside the wait),
    # so one read loop suffices. Ported from ai-flow's launcher (ai-flow's
    # `AcpClient`), with the handshake it left to the vendor: `initialize`
    # reads the agent's capabilities, `authenticate` runs when the agent
    # advertises a method, `session/load` resumes when the agent can.
    #
    # The client owns protocol mechanics only: framing, request/response
    # correlation, the session's opening, model selection against the
    # session's catalogue, the permission exchange. What an update means
    # and what a permission decision should be are the caller's (Session),
    # injected as callbacks.
    class Client
      extend T::Sig

      # The conversation broke: a JSON-RPC error, a stream ended
      # mid-request, a permission request with no usable option.
      class ProtocolError < StandardError; end

      # The agent answered a request with a JSON-RPC error. The code is
      # the protocol's; `internal?` is the one the caller may resume from —
      # the agent's own failure inside a turn, with the session still open.
      class RpcError < ProtocolError
        extend T::Sig

        INTERNAL_ERROR = -32_603

        sig { returns(Integer) }
        attr_reader :code

        # @param method [String] the request the error answered
        # @param message [String] the error's message
        # @param code [Integer] the JSON-RPC error code
        sig { params(method: String, message: String, code: Integer).void }
        def initialize(method, message, code)
          super("#{method}: #{message} (code #{code})")
          @code = code
        end

        sig { returns(T::Boolean) }
        def internal?
          code == INTERNAL_ERROR
        end
      end

      # A model id the session's catalogue does not hold — loud, since a
      # silently wrong model is worse than a failed launch.
      class UnknownModelError < ProtocolError; end

      # A model was asked for and the provider answers no method that sets one.
      class ModelSelectionUnsupportedError < ProtocolError; end

      PROTOCOL_VERSION = 1

      # What the agent said of itself at `initialize`: whether it loads
      # sessions, and which auth methods it advertises.
      class Handshake < T::Struct
        const :load_session, T::Boolean
        const :auth_methods, T::Array[String]
      end

      # A session opened: its id, the models it offers (empty when the
      # agent lists none), the model it runs as opened (nil when the agent
      # names none), and whether an earlier session was loaded into it
      # rather than a fresh one made.
      class Opened < T::Struct
        const :session_id, String
        const :available_models, T::Array[T::Hash[String, T.untyped]]
        const :current_model_id, T.nilable(String), default: nil
        const :resumed, T::Boolean
      end

      # The stopReason of a turn that completed.
      END_TURN = "end_turn"

      # @param input [IO] the agent's stdout (read side)
      # @param output [IO] the agent's stdin (write side)
      # @param on_update [Proc] receives every session/update's params
      # @param on_permission [Proc] receives a session/request_permission's
      #   params, returns :allow or :reject
      sig do
        params(
          input: IO,
          output: IO,
          on_update: T.proc.params(params: T::Hash[String, T.untyped]).void,
          on_permission: T.proc.params(params: T::Hash[String, T.untyped]).returns(Symbol),
        ).void
      end
      def initialize(input:, output:, on_update:, on_permission:)
        @input = input
        @output = output
        @on_update = on_update
        @on_permission = on_permission
        @next_id = T.let(0, Integer)
        @noise = T.let([], T::Array[String])
        @session_id = T.let(nil, T.nilable(String))
        @handshake = T.let(nil, T.nilable(Handshake))
      end

      # `initialize`, then `authenticate` with the first method the agent
      # advertises — an agent that takes its key from the environment
      # advertises none and the step is skipped.
      #
      # @return [Handshake]
      # @raise [ProtocolError]
      sig { returns(Handshake) }
      def handshake
        result = request("initialize", {
          "protocolVersion" => PROTOCOL_VERSION,
          "clientInfo" => { "name" => "dev", "version" => Dev::Version.current },
          "clientCapabilities" => { "fs" => { "readTextFile" => false, "writeTextFile" => false } },
        })
        methods = T.let(result["authMethods"], T.untyped)
        ids = methods.is_a?(Array) ? methods.filter_map { |method| method.is_a?(Hash) ? method["id"]&.to_s : nil } : []
        handshake = Handshake.new(load_session: result.dig("agentCapabilities", "loadSession") == true, auth_methods: ids)
        request("authenticate", { "methodId" => ids.fetch(0) }) unless ids.empty?
        @handshake = handshake
      end

      # Open the session the prompt runs in: `session/load` of +resume+
      # when one is named and the agent loads sessions, else `session/new`
      # — a fresh session, which the caller tells about the one it could
      # not load (Opened#resumed).
      #
      # @param cwd [String] the session's working directory
      # @param mcp_servers [Array<Hash>] ACP's `mcpServers` entries
      # @param resume [String, nil] the session id to load
      # @return [Opened]
      # @raise [ProtocolError] before #handshake, or when the conversation broke
      sig { params(cwd: String, mcp_servers: T::Array[T::Hash[String, T.untyped]], resume: T.nilable(String)).returns(Opened) }
      def open_session(cwd:, mcp_servers: [], resume: nil)
        handshake = @handshake || raise(ProtocolError, "session before initialize: no handshake")
        if resume && handshake.load_session
          result = request("session/load", { "sessionId" => resume, "cwd" => cwd, "mcpServers" => mcp_servers })
          @session_id = resume
          return Opened.new(session_id: resume, available_models: models_of(result), current_model_id: current_model_of(result), resumed: true)
        end

        result = request("session/new", { "cwd" => cwd, "mcpServers" => mcp_servers })
        session_id = result["sessionId"].to_s
        raise ProtocolError, "session/new answered no sessionId" if session_id.empty?

        @session_id = session_id
        Opened.new(session_id: session_id, available_models: models_of(result), current_model_id: current_model_of(result), resumed: false)
      end

      # Set the session's model through the provider's method: the id
      # resolved against the session's catalogue when the agent lists one
      # (exact id, exact name, or a unique name prefix), passed as typed
      # when it lists none.
      #
      # @param opened [Opened] the session
      # @param method [String, nil] the provider's `set_model` method; nil when it has none
      # @param model [String] the id or name asked for
      # @return [String] the model id set
      # @raise [ModelSelectionUnsupportedError] when the provider sets no model
      # @raise [UnknownModelError] when the catalogue holds no such model
      # @raise [ProtocolError]
      sig { params(opened: Opened, method: T.nilable(String), model: String).returns(String) }
      def select_model(opened, method:, model:)
        raise ModelSelectionUnsupportedError, "model '#{model}' cannot be selected: the provider answers no set_model method" if method.nil?

        model_id = opened.available_models.empty? ? model : self.class.resolve_model(opened.available_models, model)
        request(method, { "sessionId" => opened.session_id, "modelId" => model_id })
        model_id
      end

      # One turn in the open session: prompt and stream until the turn
      # ends. The session keeps the conversation, so a later turn
      # continues it.
      #
      # @param prompt [String]
      # @return [String] the turn's stopReason (END_TURN on success)
      # @raise [ProtocolError] no session is open, or the conversation broke
      sig { params(prompt: String).returns(String) }
      def turn(prompt:)
        session_id = @session_id || raise(ProtocolError, "session/prompt before session/new: no open session")

        response = request("session/prompt", {
          "sessionId" => session_id,
          "prompt" => [{ "type" => "text", "text" => prompt }],
        })
        response["stopReason"].to_s
      end

      class << self
        extend T::Sig

        # An asked-for model against the session's catalogue: exact id,
        # exact name, then a unique name prefix. Ambiguity and absence
        # raise, naming every model the agent offers — the error is how an
        # operator learns the exact id to pin.
        #
        # @param available [Array<Hash>] the catalogue's availableModels
        # @param model [String]
        # @return [String] the catalogue modelId
        # @raise [UnknownModelError]
        sig { params(available: T::Array[T::Hash[String, T.untyped]], model: String).returns(String) }
        def resolve_model(available, model)
          exact = available.find { |entry| entry["modelId"] == model || entry["name"] == model }
          return exact["modelId"].to_s if exact

          prefixed = available.select { |entry| entry["name"].to_s.start_with?(model) }
          return prefixed.fetch(0)["modelId"].to_s if prefixed.length == 1

          catalogue = available.map { |entry| "#{entry["name"]} (#{entry["modelId"]})" }.join(", ")
          detail = prefixed.empty? ? "not in the agent's catalogue" : "ambiguous (#{prefixed.map { |entry| entry["name"] }.join(", ")})"
          raise UnknownModelError, "model '#{model}' is #{detail} — available: #{catalogue}"
        end
      end

      private

      # The non-JSON lines the stream carried, most recent last, as many
      # as a stream's end quotes: a spawn that dies before it speaks the
      # protocol says why on stdout, and that line is the whole story.
      NOISE_QUOTED = 5

      # @param result [Hash] a session/new or session/load result
      # @return [Array<Hash>] its `models.availableModels`, or none
      sig { params(result: T::Hash[String, T.untyped]).returns(T::Array[T::Hash[String, T.untyped]]) }
      def models_of(result)
        catalogue = T.let(result.dig("models", "availableModels"), T.untyped)
        catalogue.is_a?(Array) ? catalogue.grep(Hash) : []
      end

      # @param result [Hash] a session/new or session/load result
      # @return [String, nil] its `models.currentModelId`, or nil when the agent names none
      sig { params(result: T::Hash[String, T.untyped]).returns(T.nilable(String)) }
      def current_model_of(result)
        id = T.let(result.dig("models", "currentModelId"), T.untyped)
        id.is_a?(String) && !id.empty? ? id : nil
      end

      # One request/response round trip. While waiting, notifications and
      # agent-initiated requests dispatch inline — the permission exchange
      # happens inside the session/prompt wait.
      #
      # @param method [String]
      # @param params [Hash]
      # @return [Hash] the response's result
      # @raise [ProtocolError] the agent answered with an error, or ended
      #   the stream — quoting what it printed before, when it printed
      sig { params(method: String, params: T::Hash[String, T.untyped]).returns(T::Hash[String, T.untyped]) }
      def request(method, params)
        id = (@next_id += 1)
        send_line({ "jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params })
        loop do
          line = @input.gets
          raise ProtocolError, stream_ended(method) unless line

          message = parse(line)
          next unless message

          if message["method"] && message["id"]
            handle_agent_request(message)
          elsif message["method"]
            @on_update.call(message["params"] || {}) if message["method"] == "session/update"
          elsif message["id"] == id
            error = message["error"]
            raise RpcError.new(method, error["message"].to_s, Integer(error["code"])) if error

            result = message["result"]
            return result.is_a?(Hash) ? result : {}
          end
          # Responses to other ids cannot occur under sequential usage; a
          # stray one is ignored rather than fatal.
        end
      end

      # @param message [Hash] an agent-initiated request
      # @return [void]
      sig { params(message: T::Hash[String, T.untyped]).void }
      def handle_agent_request(message)
        if message["method"] == "session/request_permission"
          params = T.let(message["params"] || {}, T::Hash[String, T.untyped])
          decision = @on_permission.call(params)
          options = T.let(params["options"] || [], T::Array[T::Hash[String, T.untyped]])
          option_id = pick_option(options, decision)
          send_line({ "jsonrpc" => "2.0", "id" => message["id"],
                      "result" => { "outcome" => { "outcome" => "selected", "optionId" => option_id } } })
        else
          # Unknown agent→client requests (fs reads were declined in the
          # initialize capabilities) get JSON-RPC's method-not-found.
          send_line({ "jsonrpc" => "2.0", "id" => message["id"],
                      "error" => { "code" => -32_601, "message" => "method not supported: #{message["method"]}" } })
        end
      end

      # The option honouring a decision: the *_once kind first (never
      # persist a widening), any matching kind as fallback.
      #
      # @param options [Array<Hash>]
      # @param decision [Symbol] :allow or :reject
      # @return [String] the chosen optionId
      # @raise [ProtocolError] when the request offers no matching option
      sig { params(options: T::Array[T::Hash[String, T.untyped]], decision: Symbol).returns(String) }
      def pick_option(options, decision)
        prefix = decision == :allow ? "allow" : "reject"
        option = options.find { |entry| entry["kind"].to_s == "#{prefix}_once" } ||
          options.find { |entry| entry["kind"].to_s.start_with?(prefix) }
        raise ProtocolError, "permission request offered no #{prefix} option" unless option

        option["optionId"].to_s
      end

      # @param method [String] the request the stream ended during
      # @return [String] the failure, quoting the stream's last noise lines
      sig { params(method: String).returns(String) }
      def stream_ended(method)
        ended = "agent ended the stream during #{method}"
        return ended if @noise.empty?

        "#{ended}; it printed: #{@noise.last(NOISE_QUOTED).join(" | ")}"
      end

      # @param line [String]
      # @return [Hash, nil] nil for junk (protocol noise degrades, not
      #   crashes); the junk is kept for a stream's end to quote
      sig { params(line: String).returns(T.nilable(T::Hash[String, T.untyped])) }
      def parse(line)
        parsed = JSON.parse(line)
        return parsed if parsed.is_a?(Hash)

        remember_noise(line)
        nil
      rescue JSON::ParserError
        remember_noise(line)
        nil
      end

      # @param line [String]
      # @return [void]
      sig { params(line: String).void }
      def remember_noise(line)
        text = line.strip
        return if text.empty?

        @noise << text
        @noise.shift while @noise.length > NOISE_QUOTED
      end

      # @param payload [Hash]
      # @return [void]
      sig { params(payload: T::Hash[String, T.untyped]).void }
      def send_line(payload)
        @output.puts(JSON.generate(payload))
        @output.flush
      end
    end
  end
end
