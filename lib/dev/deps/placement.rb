# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "set"
require_relative "../value_equality"
require_relative "environment"
require_relative "scope"

module Dev
  module Deps
    # Where the lock holds a pin: the group it was declared in (selection,
    # never install order), the environments holding it — the union over
    # every row that declares it, as the Resolver's walk learns it, or nil
    # for a universal pin (a row outside every block, and every pin of a
    # lock written before placement was recorded) — and the env axis a row
    # scoped it to ("ci" / "dev"; nil installs in every env).
    #
    # What an install filters the lock by (Lockfile#installable), what a
    # consumer's own walk restates when a pin crosses a release boundary
    # (so an export sheds it, a carried pin keeps it), and what the needs
    # table reads to narrow a use (Resolver#need_scopes).
    #
    # The lock spells it as the pin's `env` and `environments` lines, after
    # the integration's facts; `serialize` and `deserialize` are the only
    # readers and writers of that spelling.
    class Placement
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The lock's key for the env axis.
      ENV_KEY = "env"

      # The lock's keys, in the order written: what a pin's value hash holds
      # between its metadata and its admissions.
      KEYS = T.let([ENV_KEY, Environment::METADATA_KEY].freeze, T::Array[String])

      # @return [Symbol] the group the pin was declared in
      sig { returns(Symbol) }
      attr_reader :group

      # @return [Set<Environment>, nil] the environments holding the pin;
      #   nil for a universal pin
      sig { returns(T.nilable(T::Set[Environment])) }
      attr_reader :environments

      # @return [String, nil] the env the pin installs in; nil for every env
      sig { returns(T.nilable(String)) }
      attr_reader :env

      # @param group [Symbol]
      # @param environments [Enumerable<Environment>, nil] nil, or none, is universal
      # @param env [String, nil]
      sig { params(group: Symbol, environments: T.nilable(T::Enumerable[Environment]), env: T.nilable(String)).void }
      def initialize(group:, environments: nil, env: nil)
        @group = group
        held = environments ? Set.new(environments) : Set.new
        @environments = T.let(held.empty? ? nil : held.freeze, T.nilable(T::Set[Environment]))
        @env = env
        freeze
      end

      # Whether an install running in +environment+ places the pin: a
      # universal pin everywhere, a held one only where held.
      #
      # @param environment [Environment] where the install runs
      # @return [Boolean]
      sig { params(environment: Environment).returns(T::Boolean) }
      def held_in?(environment)
        held = environments
        held.nil? || held.include?(environment)
      end

      # The scope the pin was minted under: its group and env. The
      # environments are a set beside it, not one row's block.
      #
      # @return [Scope]
      sig { returns(Scope) }
      def scope
        Scope.new(group:, env:)
      end

      # @param env [String, nil] the env axis a row scoped the pin to
      # @return [Placement] this placement on that env
      sig { params(env: T.nilable(String)).returns(Placement) }
      def with_env(env)
        Placement.new(group:, environments:, env:)
      end

      # @param environments [Enumerable<Environment>] where the walk found the pin held
      # @return [Placement] this placement held there
      sig { params(environments: T::Enumerable[Environment]).returns(Placement) }
      def held_by(environments)
        Placement.new(group:, environments:, env:)
      end

      # The lock's spelling: `env` where the pin has one, then
      # `environments` (Environment.serialize) where it is held.
      #
      # @return [Hash{String => Object}]
      sig { returns(T::Hash[String, T.untyped]) }
      def serialize
        lines = T.let({}, T::Hash[String, T.untyped])
        lines[ENV_KEY] = env if env
        held = environments
        lines[Environment::METADATA_KEY] = Environment.serialize(held) if held
        lines
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [group, environments, env]
      end

      class << self
        extend T::Sig

        # The placement a lock entry's `env` and `environments` lines name,
        # under +group+.
        #
        # @param group [Symbol] the entry's group
        # @param hash [Hash{String => Object}] the entry's value hash
        # @return [Placement]
        sig { params(group: Symbol, hash: T::Hash[String, T.untyped]).returns(Placement) }
        def deserialize(group:, hash:)
          env = hash[ENV_KEY]
          new(group:, environments: Environment.deserialize(hash), env: env&.to_s)
        end
      end
    end
  end
end
