# typed: strict
# frozen_string_literal: true

require "dev/settings"
require "dev/value_equality"

module Dev
  module Plan
    # How many of a `--local` build's ready nodes run at once, and where
    # the number came from (dev#1153). The default is no cap — every ready
    # node runs the moment it is ready, as the dispatching executor does
    # (plans#104, *the driver is readiness-driven; waves are not a
    # concept*); a machine that cannot carry that caps itself once with
    # the `plan.jobs` setting, and `--jobs N` on one build wins over both.
    # The source is kept so `--dry` can say which rule is in effect.
    class JobsCap
      extend T::Sig
      include Dev::ValueEquality::Derived

      # Where the cap came from, named as the operator spelled it.
      class Source < T::Enum
        enums do
          # `--jobs N` on this build.
          Flag = new("--jobs")
          # The machine's `plan.jobs` setting.
          Setting = new(Dev::Settings::PLAN_JOBS_KEY)
          # Nothing capped it: the frontier is the limit.
          Frontier = new("frontier")
        end
      end

      # What an uncapped build prints for its limit.
      ALL_READY = "all ready"

      # @return [Integer, nil] how many passes may run at once; nil for no cap
      sig { returns(T.nilable(Integer)) }
      attr_reader :limit

      sig { returns(Source) }
      attr_reader :source

      class << self
        extend T::Sig

        # The cap in effect for one build: `--jobs` when given, else the
        # machine's setting, else none.
        #
        # @param flag [Integer, nil] `--jobs N`, already a positive count
        # @param setting [Integer, nil] `plan.jobs`, already a positive count
        # @return [JobsCap]
        sig { params(flag: T.nilable(Integer), setting: T.nilable(Integer)).returns(JobsCap) }
        def resolve(flag:, setting:)
          return new(limit: flag, source: Source::Flag) if flag
          return new(limit: setting, source: Source::Setting) if setting

          new(limit: nil, source: Source::Frontier)
        end
      end

      # @param limit [Integer, nil] how many passes may run at once; nil for no cap
      # @param source [Source] where the limit came from
      sig { params(limit: T.nilable(Integer), source: Source).void }
      def initialize(limit:, source:)
        @limit = limit
        @source = source
      end

      # @return [Boolean] whether a number caps the build
      sig { returns(T::Boolean) }
      def capped?
        !limit.nil?
      end

      # @return [String] `all ready`, or `<n> (<source>)` — `2 (plan.jobs)`, `3 (--jobs)`
      sig { returns(String) }
      def to_s
        capped? ? "#{limit} (#{source.serialize})" : ALL_READY
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [limit, source]
      end
    end
  end
end
