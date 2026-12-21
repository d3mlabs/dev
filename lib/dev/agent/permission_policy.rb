# typed: strict
# frozen_string_literal: true

module Dev
  module Agent
    # How a pass answers the agent's permission requests (ACP
    # `session/request_permission`): a forced pass allows everything — the
    # boundary is the OS user the pass runs as, not the tool gate — and an
    # unforced pass allows the read-only tool kinds alone, rejecting the
    # rest. An allowlist, not a mutating-kinds blocklist: a kind the list
    # has never seen (a protocol addition, "other") fails closed. The same
    # stance ai-flow's `decide_permission` takes today, owned here so every
    # caller of Dev::Agent runs under it.
    class PermissionPolicy
      extend T::Sig

      # The ACP tool kinds an unforced pass may allow — reads of the world,
      # never changes to it.
      READONLY_TOOL_KINDS = T.let(%w[read search fetch think].freeze, T::Array[String])

      # One request decided: the tool's kind and title as the agent named
      # them, and the answer.
      class Decision < T::Struct
        extend T::Sig

        const :kind, String
        const :title, String
        const :allowed, T::Boolean

        # The answer as the client's permission callback speaks it.
        #
        # @return [Symbol] :allow or :reject
        sig { returns(Symbol) }
        def outcome
          allowed ? :allow : :reject
        end

        # The word the streams print.
        #
        # @return [String]
        sig { returns(String) }
        def word
          allowed ? "allow" : "reject"
        end
      end

      # @param force [Boolean] whether the pass may change the checkout
      sig { params(force: T::Boolean).void }
      def initialize(force:)
        @force = force
      end

      # @param params [Hash] the session/request_permission params
      # @return [Decision]
      sig { params(params: T::Hash[String, T.untyped]).returns(Decision) }
      def decide(params)
        kind = params.dig("toolCall", "kind").to_s
        title = params.dig("toolCall", "title").to_s
        Decision.new(kind: kind, title: title, allowed: @force || READONLY_TOOL_KINDS.include?(kind))
      end
    end
  end
end
