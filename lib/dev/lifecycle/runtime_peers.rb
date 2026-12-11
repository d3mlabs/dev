# typed: strict
# frozen_string_literal: true

require "dev/deps/dependency"
require "dev/deps/lockfile_store"
require_relative "closure"
require_relative "exported_pins"
require_relative "peer_destination"
require_relative "peer_placement"
require_relative "platform"
require_relative "runtime"
require_relative "target"

module Dev
  module Lifecycle
    # What `dev run` places before the launch: the target's exported pins
    # (ExportedPins — what its archive would carry across the release
    # boundary, read from this host's lock, which is the lock the stage
    # was built against) into the runtime its closure pins. The runtime
    # is a pin of an integration that contributes a Runtime (the `steam`
    # depot) in a group the target's closure installs, executing the
    # platform this host does: a closure pinning none has nothing bare to
    # place into (the target's own `run:` is the runtime, or nothing is),
    # and one pinning several is refused naming them — one launch loads
    # one runtime.
    #
    # The graph, the lock, the runtimes, the exports reader, the placement
    # and what this host executes are fixed for a run and so
    # constructor-owned; the target is per call.
    class RuntimePeers
      extend T::Sig

      # Asked while the graph is unbound (the lock was unreadable at load).
      class UnresolvedGraphError < RuntimeError; end

      # The target's closure pins more than one runtime this host executes.
      class SeveralRuntimesError < RuntimeError; end

      # @param closure [Closure, nil] the project's dependency graph; nil when the lock was unreadable
      # @param lock_store [Deps::LockfileStore] where the project's lock is read from
      # @param runtimes [Hash{Symbol => Runtime}] by the integration whose pins each materialises
      # @param exports [ExportedPins] what a target's archive exports
      # @param placement [PeerPlacement] what puts the peers there
      # @param executes [Platform] the platform this host executes
      sig do
        params(
          closure: T.nilable(Closure),
          lock_store: Deps::LockfileStore,
          runtimes: T::Hash[Symbol, Runtime],
          exports: ExportedPins,
          placement: PeerPlacement,
          executes: Platform,
        ).void
      end
      def initialize(closure:, lock_store:, runtimes:, exports:, placement:, executes:)
        @closure = closure
        @lock_store = lock_store
        @runtimes = runtimes
        @exports = exports
        @placement = placement
        @executes = executes
      end

      # Place +target+'s exported peers into the runtime its closure pins.
      #
      # @param target [Target]
      # @return [Array<PeerPlacement::PlacedPeer>] empty when the target's
      #   closure pins no runtime this host executes, or it exports nothing
      # @raise [UnresolvedGraphError]
      # @raise [SeveralRuntimesError]
      # @raise [ExportedPins::UnresolvedGraphError]
      # @raise [Deps::LockfileStore::RetiredBuildLockError]
      # @raise [Closure::ForeignTargetError]
      # @raise [StandardError] a runtime's or a layout's refusal
      sig { params(target: Target).returns(T::Array[PeerPlacement::PlacedPeer]) }
      def place(target)
        pin = runtime_pin(target)
        return [] if pin.nil?

        exports = @exports.exports(target)
        return [] if exports.empty?

        runtime = @runtimes.fetch(pin.integration)
        @placement.place(exports, PeerDestination::Runtime.new(root: runtime.root_of(pin), platform: @executes))
      end

      private

      # The one pin of the target's closure that materialises a runtime
      # this host executes, or nil.
      #
      # @param target [Target]
      # @return [Deps::Dependency, nil]
      # @raise [SeveralRuntimesError]
      sig { params(target: Target).returns(T.nilable(Deps::Dependency)) }
      def runtime_pin(target)
        groups = closure!.groups(target)
        here = @lock_store.read.pins.select do |pin|
          runtime = @runtimes[pin.integration]
          !runtime.nil? && groups.include?(pin.group) && runtime.platform_of(pin) == @executes
        end
        return here.first if here.size <= 1

        raise SeveralRuntimesError,
          "#{target} is run against #{here.size} runtimes this host executes: #{here.map { |pin| "#{pin.name}@#{pin.version}" }.join(", ")} — " \
            "one launch loads one runtime; narrow the target's `deps:` to the group holding the one it runs in"
      end

      # @return [Closure]
      # @raise [UnresolvedGraphError]
      sig { returns(Closure) }
      def closure!
        @closure || raise(UnresolvedGraphError,
          "the targets' dependency graph is unbound: the lock could not be read against dev.yml — run `dev deps update`")
      end
    end
  end
end
