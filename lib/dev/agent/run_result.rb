# typed: strict
# frozen_string_literal: true

module Dev
  module Agent
    # What a completed run leaves: the session it ran in (what `--resume`
    # takes), the last turn's stopReason, the agent's text across its
    # turns, the model id the session was set to (nil for the agent's own
    # default), and the transport resumes it took.
    class RunResult < T::Struct
      extend T::Sig

      const :session_id, String
      const :stop_reason, String
      const :text, String
      const :model, T.nilable(String)
      const :resumes, T::Array[String]

      # Whether the last turn completed.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def completed?
        stop_reason == Client::END_TURN
      end
    end
  end
end
