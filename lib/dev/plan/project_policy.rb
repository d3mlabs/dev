# typed: strict
# frozen_string_literal: true

require "pathname"
require "yaml"
require "dev/value_equality"
require_relative "rework_rule"

module Dev
  module Plan
    # What a project says about the drivers that build its plans — the
    # `plan:` block of its dev.yml (dev#1338):
    #
    #   plan:
    #     rework: 3     # passes the driver spends on one 💥/❌ PR before it stops
    #
    # Read from the checkout the driver runs in, as the project's own
    # rule — where `plan.runner`, `plan.jobs` and `plan.watch_tick` are
    # the machine's (dev's settings, never a checkout's dev.yml). A
    # checkout without a dev.yml, or one without the block, has the
    # default policy. Stateless reader; the block is the value.
    class ProjectPolicy
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The block is not a policy: a key of the wrong shape.
      class MalformedPolicyError < RuntimeError; end

      # The dev.yml key, and the block's key.
      KEY = "plan"
      REWORK_KEY = "rework"

      # @return [Integer] the rework passes per PR before the driver stops
      sig { returns(Integer) }
      attr_reader :rework_cap

      # @param rework_cap [Integer]
      sig { params(rework_cap: Integer).void }
      def initialize(rework_cap: ReworkRule::DEFAULT_CAP)
        @rework_cap = rework_cap
      end

      # The policy of a checkout that states none.
      DEFAULT = T.let(new.freeze, ProjectPolicy)

      class << self
        extend T::Sig

        # The policy of the checkout at +root+: its dev.yml's `plan:`
        # block, DEFAULT without a dev.yml or without the block.
        #
        # @param root [Pathname] the checkout the driver runs in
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
          raise MalformedPolicyError, "dev.yml `#{KEY}:` is a mapping (`#{REWORK_KEY}:`)" unless raw.is_a?(Hash)

          unknown = raw.keys.map(&:to_s) - [REWORK_KEY]
          raise MalformedPolicyError, "dev.yml `#{KEY}:` has no key #{unknown.map(&:inspect).join(", ")} — only `#{REWORK_KEY}:`" unless unknown.empty?

          new(rework_cap: parse_cap(raw[REWORK_KEY]))
        end

        private

        # @param raw [Object, nil] the `rework:` value
        # @return [Integer] the cap; the default for nil
        # @raise [MalformedPolicyError] anything but a count of one or more
        sig { params(raw: T.untyped).returns(Integer) }
        def parse_cap(raw)
          return ReworkRule::DEFAULT_CAP if raw.nil?
          return raw if raw.is_a?(Integer) && raw.positive?

          raise MalformedPolicyError, "dev.yml `#{KEY}: #{REWORK_KEY}:` is a count of passes, one or more, not #{raw.inspect}"
        end
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@rework_cap]
      end
    end
  end
end
