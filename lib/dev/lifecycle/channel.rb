# typed: strict
# frozen_string_literal: true

require_relative "target"
require_relative "target_pattern"
require_relative "publisher_spec"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # One destination `deploy` ships to: a `deploy` child in dev.yml, or a
    # channel the lock contributes. Carries its name, the targets it ships
    # (`targets:`, a list of patterns in the target grammar) and its
    # protocol (the PublisherSpec). The accept set is the shape of one
    # shipment — a deploy ships the channel whole, and moves its head once
    # — so it is decided in dev.yml and nothing at deploy time narrows or
    # widens it: each pattern names its config (a declaration with several
    # is refused until it does) and may leave the platform open, one
    # target shipping per platform it spans.
    #
    # An integration channel may carry options: the mapping under the
    # channel's own name on the `deploy` child (`steam: { app: 480, … }`).
    # They are the publisher's vocabulary: the channel carries them as the
    # YAML delivered them and the publisher parses and validates them. A
    # script channel has none.
    #
    # Owns the invariants that a channel accepts something, and that what
    # it accepts is decided down to the config.
    class Channel < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      # `targets:` on the channel lists no pattern.
      class EmptyAcceptSetError < ArgumentError; end

      # A `targets:` pattern leaves the config open on a declaration with
      # several: nothing at deploy time picks one.
      class ConfigNotNamedError < ArgumentError; end

      # What `dev help deploy` shows beside a channel declared without `desc`.
      NO_DESCRIPTION = "(no description)"

      Options = T.type_alias { T::Hash[String, T.untyped] }

      const :name, String
      const :desc, String, default: NO_DESCRIPTION
      # In declaration order; the order the artifacts ship in.
      const :accepts, T::Array[TargetPattern]
      const :publisher, PublisherSpec
      # The publisher's options as dev.yml delivered them; empty for a
      # script channel and for an integration channel configured by its
      # accept set alone.
      const :options, Options, default: {}

      # @param name [String] the `deploy` child's key
      # @param accepts [Array<TargetPattern>] the `targets:` patterns, non-empty
      # @param publisher [PublisherSpec] the protocol as declared
      # @param desc [String]
      # @param options [Hash{String => Object}] the publisher's options
      # @raise [EmptyAcceptSetError]
      # @raise [ConfigNotNamedError]
      sig { params(name: String, accepts: T::Array[TargetPattern], publisher: PublisherSpec, desc: String, options: Options).void }
      def initialize(name:, accepts:, publisher:, desc: NO_DESCRIPTION, options: {})
        super
        raise EmptyAcceptSetError, "channel '#{name}': `targets:` lists no target — name the targets it accepts" if accepts.empty?

        accepts.each do |pattern|
          next unless pattern.declaration.configs.size > 1 && pattern.config.nil?

          configs = pattern.declaration.configs
          raise ConfigNotNamedError,
            "channel '#{name}': `targets:` entry '#{pattern}' spans #{configs.map(&:serialize).join(" and ")} — a channel's target " \
              "names its config (#{configs.map { |config| "#{pattern}-#{config.serialize}" }.join(", ")})"
        end
      end

      # Every target the channel ships, in accept order, each once: one per
      # platform each pattern spans, the config as the pattern names it.
      #
      # @return [Array<Target>]
      sig { returns(T::Array[Target]) }
      def targets
        accepts.flat_map(&:targets).uniq
      end

      # Whether a target is inside the accept set.
      #
      # @param target [Target]
      # @return [Boolean]
      sig { params(target: Target).returns(T::Boolean) }
      def accepts?(target)
        accepts.any? { |pattern| pattern.matches?(target) }
      end

      # This channel with options set for one deploy — what the publisher's
      # flags (Publisher#flags) say on the command line, over what dev.yml
      # declared: a flag given wins, one left out leaves the declaration.
      #
      # @param given [Hash{String => Object}] option → value, the flags' values as typed
      # @return [Channel]
      sig { params(given: Options).returns(Channel) }
      def with_options(given)
        Channel.new(name:, accepts:, publisher:, desc:, options: options.merge(given))
      end

      sig { returns(String) }
      def to_s
        name
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [name, desc, accepts, publisher, options]
      end
    end
  end
end
