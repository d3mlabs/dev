# typed: strict
# frozen_string_literal: true

require_relative "client"

module Dev
  module Agent
    # An agent CLI's own failure, as it tells it: one `Error: <Class>:
    # <message>` line on the message channel, then a turn closed as if
    # complete (ai-flow#219: `Error: RetriableError: [unavailable] PING
    # timed out` after the backend connection dropped). Read off a turn's
    # last line only — the failure ends the turn — so an agent that quotes
    # such a line in the middle of an answer is not misread. The shape is
    # the ACP agents' common one; no vendor is named by it.
    class CliError < T::Struct
      extend T::Sig

      const :name, String
      const :message, String

      LINE = T.let(/\AError: (?<name>[A-Z]\w*Error): (?<message>.+)\z/, Regexp)

      # The CLIs' word for a failure of their own channel to the backend —
      # the connection dropped, a ping timed out, a stream was cancelled —
      # as opposed to one about the request (auth, quota, a bad model).
      RETRIABLE = "RetriableError"

      # The name given to the other way a turn fails on the agent's side:
      # a JSON-RPC internal error answering `session/prompt` instead of a
      # stop reason (dev#1161's pass). Not a line the CLI printed, but the
      # same fact — the agent broke mid-turn with the session open — told
      # in the same shape so the stream and the resume prompt read alike.
      INTERNAL = "InternalError"

      class << self
        extend T::Sig

        # @param error [Client::RpcError] the internal error the prompt was answered with
        # @return [CliError]
        sig { params(error: Client::RpcError).returns(CliError) }
        def internal(error)
          new(name: INTERNAL, message: error.message)
        end

        # @param text [String] a turn's whole message text
        # @return [CliError, nil] the failure the turn ended on, if any
        sig { params(text: String).returns(T.nilable(CliError)) }
        def ending(text)
          match = LINE.match(text.strip.lines.last.to_s.strip)
          return nil unless match

          new(name: T.must(match[:name]), message: T.must(match[:message]))
        end
      end

      # @return [Boolean] whether the CLI itself calls this failure retriable
      sig { returns(T::Boolean) }
      def retriable?
        name == RETRIABLE
      end

      # @return [String] the line as the CLI printed it
      sig { returns(String) }
      def to_s
        "Error: #{name}: #{message}"
      end
    end
  end
end
