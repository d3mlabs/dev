# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require "dev/wsl_config"
require_relative "host_name"

module Dev
  module Fleet
    # One machine the fleet puts slots on, as the pools file's `hosts:`
    # block declares it: its name (HostName) — the key a pool's `hosts: {
    # <name>: <slots> }` names, and the name a host finds its own plan by
    # once `dev runner join --as <name>` recorded it there — and the facts
    # `apply` needs of the host beyond slots. One fact today: the WSL VM's
    # memory (`wsl_memory: 48GB`, spelled as `.wslconfig` spells it), the
    # `.wslconfig` ratchet plans#95 moved here from the registering
    # checkout's reach. Every host is of one kind, `bare-metal` (KIND):
    # a machine an operator joined, whose management slot is the fleet's
    # hands on it (dev#1208); the plan writes the kind so a later dev
    # reading another kind refuses it. Anything else about a host's shape
    # is a later plan's under plans#26.
    class Host
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A host name that is no GitHub label (HostName), or a fact with a
      # value that cannot be.
      class InvalidHostError < ArgumentError; end

      WSL_MEMORY_KEY = "wsl_memory"

      # The one kind of host a plan declares, and the plan's key for it.
      KIND = "bare-metal"
      KIND_KEY = "kind"

      # The facts a host's line may carry.
      FACT_KEYS = T.let([WSL_MEMORY_KEY].freeze, T::Array[String])

      sig { returns(HostName) }
      attr_reader :host_name

      # The WSL VM's memory in whole GiB; nil for a host declaring none.
      sig { returns(T.nilable(Integer)) }
      attr_reader :wsl_memory_gib

      # @param name [String] the host's name, a GitHub label
      # @param wsl_memory_gib [Integer, nil]
      # @raise [InvalidHostError]
      sig { params(name: String, wsl_memory_gib: T.nilable(Integer)).void }
      def initialize(name:, wsl_memory_gib: nil)
        if wsl_memory_gib && wsl_memory_gib < 1
          raise InvalidHostError, "host #{name}: `#{WSL_MEMORY_KEY}:` is #{wsl_memory_gib} GiB — a VM has at least one"
        end

        @host_name = T.let(Host.host_name(name), HostName)
        @wsl_memory_gib = wsl_memory_gib
      end

      class << self
        extend T::Sig

        # @param name [String]
        # @return [HostName]
        # @raise [InvalidHostError] the name is no GitHub label
        sig { params(name: String).returns(HostName) }
        def host_name(name)
          HostName.new(name)
        rescue HostName::NotALabelError => e
          raise InvalidHostError, e.message
        end
      end

      # The name as the pools file and the plan spell it.
      #
      # @return [String]
      sig { returns(String) }
      def name
        @host_name.to_s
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
        [@host_name, @wsl_memory_gib]
      end
    end
  end
end
