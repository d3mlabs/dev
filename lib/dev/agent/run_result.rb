# typed: strict
# frozen_string_literal: true

module Dev
  module Agent
    # The token usage an agent reported for its session — ACP's
    # `usage_update`: the tokens in context and the context window's size,
    # the last report standing. What a caller's result line quotes; an
    # agent that reports none leaves the run without one.
    class Usage < T::Struct
      extend T::Sig

      const :used, Integer
      const :size, Integer

      class << self
        extend T::Sig

        # Read a `usage_update`'s fields.
        #
        # @param update [Hash] the `update` object of a session/update
        # @return [Usage, nil] nil when either count is missing or not a number
        sig { params(update: T::Hash[String, T.untyped]).returns(T.nilable(Usage)) }
        def from_update(update)
          used = update["used"]
          size = update["size"]
          return nil unless used.is_a?(Integer) && size.is_a?(Integer)

          new(used: used, size: size)
        end
      end

      # @return [String] `53000/200000 tokens`
      sig { returns(String) }
      def to_s
        "#{used}/#{size} tokens"
      end
    end

    # What a completed run leaves: the session it ran in (what `--resume`
    # takes), the last turn's stopReason, the agent's text across its
    # turns, the model id it ran as — the one selected, else the one the
    # agent opened the session with (nil when it named none) — the
    # transport resumes it took, and the token usage the agent last
    # reported (nil when it reported none).
    class RunResult < T::Struct
      extend T::Sig

      const :session_id, String
      const :stop_reason, String
      const :text, String
      const :model, T.nilable(String)
      const :resumes, T::Array[String]
      const :usage, T.nilable(Usage), default: nil

      # Whether the last turn completed.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def completed?
        stop_reason == Client::END_TURN
      end

      # The usage in words for a result line.
      #
      # @return [String] the usage, or that none was reported
      sig { returns(String) }
      def usage_label
        usage ? usage.to_s : "token usage not reported"
      end
    end
  end
end
