# typed: strict
# frozen_string_literal: true

require "pathname"
require "yaml"
require_relative "../value_equality"

module Dev
  module Plan
    # What a project says about the plan drivers run from its checkout —
    # the `plan:` block of its dev.yml:
    #
    #   plan:
    #     watch_tick: 30           # seconds between a watching driver's re-derivations
    #
    # A driver under `--watch` re-reads the reach and derives every node
    # again at least every tick, whether or not a pass ended (dev#1178):
    # a PR merged by hand, an issue closed by hand, show on every surface
    # within it. One reach read per tick per driver is the cost, so a
    # plan with many external blockers raises it here. Read from the
    # checkout the driver runs from; a checkout without a dev.yml, or one
    # without the block, has the default policy (DEFAULT). Stateless
    # reader; the block is the value.
    class ProjectPolicy
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The block is not a policy: a key of the wrong shape.
      class MalformedPolicyError < RuntimeError; end

      # The dev.yml key, and the block's keys.
      KEY = "plan"
      WATCH_TICK_KEY = "watch_tick"

      # The tick a checkout that names none runs at: thirty seconds, the
      # fallback relay plans#121's events replace where a relay exists.
      DEFAULT_WATCH_TICK = 30

      # @return [Integer] seconds between a watching driver's re-derivations
      sig { returns(Integer) }
      attr_reader :watch_tick

      # @param watch_tick [Integer] seconds, a positive count
      sig { params(watch_tick: Integer).void }
      def initialize(watch_tick: DEFAULT_WATCH_TICK)
        @watch_tick = watch_tick
      end

      # The policy of a checkout that states none.
      DEFAULT = T.let(new.freeze, ProjectPolicy)

      class << self
        extend T::Sig

        # The policy of the checkout at +root+: its dev.yml's `plan:` block,
        # DEFAULT without a dev.yml or without the block.
        #
        # @param root [Pathname] the checkout the driver runs from
        # @return [ProjectPolicy]
        # @raise [MalformedPolicyError]
        sig { params(root: Pathname).returns(ProjectPolicy) }
        def load(root)
          path = root / Dev::DEV_YAML_FILENAME
          return DEFAULT unless path.file?

          yaml = YAML.safe_load(path.read) || {}
          parse(yaml.is_a?(Hash) ? yaml[KEY] : nil)
        end

        # @param raw [Object, nil] the `plan:` block as YAML delivered it
        # @return [ProjectPolicy] DEFAULT for nil
        # @raise [MalformedPolicyError]
        sig { params(raw: T.untyped).returns(ProjectPolicy) }
        def parse(raw)
          return DEFAULT if raw.nil?
          raise MalformedPolicyError, "dev.yml `#{KEY}:` is a mapping (`#{WATCH_TICK_KEY}:`)" unless raw.is_a?(Hash)

          tick = raw[WATCH_TICK_KEY]
          return DEFAULT if tick.nil?

          new(watch_tick: parse_watch_tick(tick))
        end

        private

        # @param raw [Object] the `watch_tick:` value
        # @return [Integer] the tick, a positive count of seconds
        # @raise [MalformedPolicyError]
        sig { params(raw: T.untyped).returns(Integer) }
        def parse_watch_tick(raw)
          return raw if raw.is_a?(Integer) && raw.positive?

          raise MalformedPolicyError,
            "dev.yml `#{KEY}: #{WATCH_TICK_KEY}:` is `#{raw}`; it must be a positive count of seconds"
        end
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@watch_tick]
      end
    end
  end
end
