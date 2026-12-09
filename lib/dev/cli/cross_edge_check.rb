# typed: strict
# frozen_string_literal: true

require "dev/lifecycle"
require_relative "placement"
require_relative "target_placement"

module Dev
  module Cli
    # The load-time check over the project's cross edges. A `depends_on:`
    # edge between targets of two platforms — the win64 app on the linux64
    # pak tool — is a build-host tool the consumer's build runs, so the
    # dependency's platform must be one the consumer's environment
    # executes: the image's OS for an image placement, the build's own
    # platform for a host placement, since a host produces only its own
    # and a host-placed build lands on a host of its platform
    # (TargetPlacement#environment_executes?). Both are facts of the
    # declarations and the lock, the same on every machine, so a cross
    # edge the environment cannot run is refused at load naming both
    # targets. What an image *produces* is never asked — that is the
    # project's claim, proven by the build (PlacementBinder); what it
    # *executes* is its OS's, a fact of the pin.
    #
    # A same-platform edge has nothing to check: the stage reached along
    # it is what the build itself produces. An edge from or to a
    # platform-less target is no cross edge — a check building on the
    # editor runs whatever its launcher runs, and whether its own
    # placement executes that is `run`'s question of this machine
    # (TargetPlacement#executes?), never the load's.
    class CrossEdgeCheck
      extend T::Sig

      # A cross edge whose dependency's platform the consumer's
      # environment does not execute.
      class InexecutableDependencyError < ArgumentError; end

      # @param closure [Lifecycle::Closure] the project's graph, its edges resolved
      # @param placements [Hash{String => TargetPlacement}] where each
      #   declaration's builds run, by name (PlacementBinder#bind_targets)
      sig { params(closure: Lifecycle::Closure, placements: T::Hash[String, TargetPlacement]).void }
      def initialize(closure:, placements:)
        @closure = closure
        @placements = placements
      end

      # Walk every node's edges and refuse the first cross edge whose
      # dependency the node's environment does not execute.
      #
      # @return [void]
      # @raise [InexecutableDependencyError]
      sig { void }
      def assert_executable!
        @placements.each_value do |placement|
          # Edges are per platform, so one target per platform stands for
          # every config of it.
          placement.declaration.targets.uniq(&:platform).each do |target|
            @closure.edges(target).each { |dependency| assert_edge!(placement, target, dependency) }
          end
        end
      end

      private

      # @param placement [TargetPlacement] the consumer's declaration's placements
      # @param target [Lifecycle::Target] the consumer
      # @param dependency [Lifecycle::Target] one target it builds on
      # @return [void]
      # @raise [InexecutableDependencyError]
      sig { params(placement: TargetPlacement, target: Lifecycle::Target, dependency: Lifecycle::Target).void }
      def assert_edge!(placement, target, dependency)
        platform = dependency.platform
        return if platform.nil? || target.platform.nil? || platform == target.platform
        return if placement.environment_executes?(target, platform)

        environment = environment_name(placement.placement_for(target), target)
        raise InexecutableDependencyError,
          "`#{target}` depends on `#{dependency}` across platforms, and #{environment}, where `#{target}` builds, " \
            "does not execute #{platform} — a cross edge is a build-host tool the build runs: depend on a target of a " \
            "platform #{environment} executes, or place `#{target}` in an environment that executes #{platform}"
      end

      # @param placement [Placement] where the consumer builds
      # @param target [Lifecycle::Target] the consumer, whose platform names its host
      # @return [String] the environment as the message names it
      sig { params(placement: Placement, target: Lifecycle::Target).returns(String) }
      def environment_name(placement, target)
        case placement
        when Placement::Host then "the #{target.platform} host"
        when Placement::Image then placement.name
        else
          # simplecov:disable — the sealed placement has no third shape;
          # T.absurd keeps the static proof.
          T.absurd(placement)
          # simplecov:enable
        end
      end
    end
  end
end
