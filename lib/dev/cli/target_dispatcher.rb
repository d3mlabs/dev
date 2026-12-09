# typed: strict
# frozen_string_literal: true

require "dev/lifecycle"
require_relative "dispatch"
require_relative "dispatch_resolver"
require_relative "placement"
require_relative "target_placement"

module Dev
  module Cli
    # Where a target's verb executes, answered from what the composition
    # root bound at load: the target's declaration placement — its
    # `environment:` for the target's platform — checked buildable on this
    # machine (TargetPlacement#buildable_here?: a host placement produces
    # this machine's platform alone), then
    # resolved against the host rule into a Dispatch (DispatchResolver). The
    # step `build` and `package` share between selecting the target and
    # handing their env to the dispatch; `dev help build` reads the same
    # placements for its environment column.
    #
    # The placements are those of every declaration, keyed by name. The
    # root leaves them empty when the lock could not place them at load (it
    # said why on stderr and kept the tree so the re-lock stays reachable), so a
    # verb asked to run then refuses rather than guess — the same posture as
    # ProjectCommand#placement!.
    class TargetDispatcher
      extend T::Sig

      # A target's declaration has no placement bound: the lock could not place it
      # at load (unreadable, or written by another dev's template).
      class UnboundTargetError < RuntimeError; end

      # @param placements [Hash{String => TargetPlacement}] one per declared
      #   declaration, as PlacementBinder#bind_targets returns them; empty when
      #   the lock was unreadable
      # @param resolver [DispatchResolver] the one decision site of native vs remote
      sig { params(placements: T::Hash[String, TargetPlacement], resolver: DispatchResolver).void }
      def initialize(placements:, resolver:)
        @placements = placements
        @resolver = resolver
      end

      # Whether the target's declaration has a placement bound — false only when
      # the lock could not place it at load, the state `dev help` renders
      # without an environment column.
      #
      # @param target [Lifecycle::Target]
      # @return [Boolean]
      sig { params(target: Lifecycle::Target).returns(T::Boolean) }
      def bound?(target)
        @placements.key?(target.declaration.name)
      end

      # Where a target is declared to run.
      #
      # @param target [Lifecycle::Target]
      # @return [Placement]
      # @raise [UnboundTargetError]
      sig { params(target: Lifecycle::Target).returns(Placement) }
      def placement_for(target)
        target_placement(target).placement_for(target)
      end

      # Whether this machine can produce the target where it is placed
      # (TargetPlacement#buildable_here?).
      #
      # @param target [Lifecycle::Target]
      # @return [Boolean]
      # @raise [UnboundTargetError]
      sig { params(target: Lifecycle::Target).returns(T::Boolean) }
      def buildable_here?(target)
        target_placement(target).buildable_here?(target)
      end

      # Whether the target's placement executes its binaries
      # (TargetPlacement#executes?).
      #
      # @param target [Lifecycle::Target]
      # @return [Boolean]
      # @raise [UnboundTargetError]
      sig { params(target: Lifecycle::Target).returns(T::Boolean) }
      def executes?(target)
        target_placement(target).executes?(target)
      end

      # The dispatch a verb over +target+ hands its env to.
      #
      # @param target [Lifecycle::Target]
      # @param runner [String, nil] a label `--runner` named; nil to resolve
      # @param container [Boolean] whether `--container` forces the local container
      # @return [Dispatch]
      # @raise [UnboundTargetError]
      # @raise [TargetPlacement::HostDoesNotProduceError] a host target of a
      #   platform this machine is not, asked to run here
      # @raise [DispatchResolver::ConflictingDispatchFlagsError]
      # @raise [DispatchResolver::NoContainerForHostError]
      # @raise [HostRule::ContainerDriftError]
      sig { params(target: Lifecycle::Target, runner: T.nilable(String), container: T::Boolean).returns(Dispatch) }
      def dispatch_for(target, runner: nil, container: false)
        placement = target_placement(target)
        # A target forced onto a runner or into the container is produced
        # there, not here: the host's platform has no say.
        placement.assert_buildable_here!(target) unless runner || container
        @resolver.resolve(placement.placement_for(target), subject: target.name, runner:, container:)
      end

      private

      # @param target [Lifecycle::Target]
      # @return [TargetPlacement]
      # @raise [UnboundTargetError]
      sig { params(target: Lifecycle::Target).returns(TargetPlacement) }
      def target_placement(target)
        @placements[target.declaration.name] || raise(UnboundTargetError,
          "`#{target}` has no environment bound: the lock could not place it at load — re-lock it (dev deps update) and retry")
      end
    end
  end
end
