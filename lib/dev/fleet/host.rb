# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require "dev/wsl_config"

module Dev
  module Fleet
    # One machine the fleet puts slots on, as the pools file's `hosts:`
    # block declares it: its name — the key a pool's `hosts: { <name>:
    # <slots> }` names, and the name a host finds its own plan by — and the
    # facts `apply` needs of the host beyond slots. One fact today: the WSL
    # VM's memory (`wsl_memory: 48GB`, spelled as `.wslconfig` spells it),
    # the `.wslconfig` ratchet plans#95 moved here from the registering
    # checkout's reach. Anything else about a host's shape is a later
    # plan's under plans#26.
    class Host
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A host name that cannot be a key on both sides (empty, or with
      # whitespace), or a fact with a value that cannot be.
      class InvalidHostError < ArgumentError; end

      WSL_MEMORY_KEY = "wsl_memory"

      # The facts a host's line may carry.
      FACT_KEYS = T.let([WSL_MEMORY_KEY].freeze, T::Array[String])

      sig { returns(String) }
      attr_reader :name

      # The WSL VM's memory in whole GiB; nil for a host declaring none.
      sig { returns(T.nilable(Integer)) }
      attr_reader :wsl_memory_gib

      # @param name [String]
      # @param wsl_memory_gib [Integer, nil]
      # @raise [InvalidHostError]
      sig { params(name: String, wsl_memory_gib: T.nilable(Integer)).void }
      def initialize(name:, wsl_memory_gib: nil)
        raise InvalidHostError, "#{name.inspect} cannot be a host's name (empty, or holding whitespace)" if name.empty? || name.match?(/\s/)
        if wsl_memory_gib && wsl_memory_gib < 1
          raise InvalidHostError, "host #{name}: `#{WSL_MEMORY_KEY}:` is #{wsl_memory_gib} GiB — a VM has at least one"
        end

        @name = name
        @wsl_memory_gib = wsl_memory_gib
      end

      # The facts as the pools file and the plan spell them: `wsl_memory:
      # 48GB`, in WSL's own notation; nothing for a host declaring none.
      #
      # @return [Hash{String => String}]
      sig { returns(T::Hash[String, String]) }
      def facts
        memory = @wsl_memory_gib
        memory ? { WSL_MEMORY_KEY => "#{memory}GB" } : {}
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@name, @wsl_memory_gib]
      end
    end
  end
end
