# typed: strict
# frozen_string_literal: true

require "dev/lifecycle/series"
require "dev/value_equality"
require "dev/version"

module Dev
  module Fleet
    # A project the fleet's plan may name a workflow of, at the version
    # the fleet holds it: one the lock pins (`gh "d3mlabs/ai-flow", "^1"`
    # → ai-flow at 1.3.0), or dev itself at the version building the
    # plan. The version is what a group's admitted workflow derives its
    # ref from — the series tag of the version, `v<major>`, the `@v1` a
    # caller workflow names (plans#105, plans#132) — so the plan pins
    # what the lock pins, and moves when the lock moves.
    class PinnedProject
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The pinned version is not a version, so it belongs to no series
      # and no ref can be derived from it.
      class NoSeriesError < ArgumentError; end

      # The name a pools file spells the running dev by: no lock pins dev
      # to itself, and its workflows ride at the series of the dev
      # building the plan.
      DEV = "dev"

      # Where the running dev's workflows live.
      DEV_REPO = "d3mlabs/dev"

      class << self
        extend T::Sig

        # The running dev as a pinned project: `d3mlabs/dev` at the
        # version of the dev building the plan.
        #
        # @param version [String] dev's version; this dev's by default
        # @return [PinnedProject]
        sig { params(version: String).returns(PinnedProject) }
        def running_dev(version: Dev::Version.current)
          new(name: DEV, repo: DEV_REPO, version: version)
        end
      end

      # @return [String] the pin's name, as a pools file names the project (`ai-flow`)
      sig { returns(String) }
      attr_reader :name

      # @return [String] `owner/repo`
      sig { returns(String) }
      attr_reader :repo

      # @return [String] the exact version pinned, without a tag prefix (`1.3.0`)
      sig { returns(String) }
      attr_reader :version

      # @param name [String]
      # @param repo [String]
      # @param version [String]
      sig { params(name: String, repo: String, version: String).void }
      def initialize(name:, repo:, version:)
        @name = name
        @repo = repo
        @version = version
        freeze
      end

      # The series the pinned version belongs to: the `v<major>` an
      # admitted workflow's ref names.
      #
      # @return [Dev::Lifecycle::Series]
      # @raise [NoSeriesError]
      sig { returns(Lifecycle::Series) }
      def series
        Lifecycle::Series.of(@version)
      rescue Lifecycle::Series::NotAVersionError
        raise NoSeriesError, "#{@name} is pinned at #{@version.inspect}, which is not a version — a workflow's ref is the series tag " \
          "(v<major>) of the project's pinned version, and #{@version.inspect} belongs to no series"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@name, @repo, @version]
      end
    end
  end
end
