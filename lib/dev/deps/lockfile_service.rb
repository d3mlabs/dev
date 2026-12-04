# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "dependency"
require_relative "lockfile"
require_relative "lockfile_store"
require_relative "pin_carryover"
require_relative "pin_service"
require_relative "resolver"
require_relative "scoped_declaration"
require_relative "unlock_set"

module Dev
  module Deps
    # The project's lock: the questions asked over the lock and the
    # manifest together. Re-locks the lock on disk against a resolution
    # (PinCarryover) and reads it against the manifest's declarations
    # (drift). The file itself is LockfileStore's; nothing about the
    # manifest is recorded in it.
    class LockfileService
      extend T::Sig

      # What the manifest asks that the lock does not answer, and what the
      # lock pins that the manifest no longer asks for. None of either is a
      # lock that answers its manifest.
      class Drift < T::Struct
        extend T::Sig

        # Whether the project was ever locked; with no lock, every
        # declaration is unanswered.
        const :locked, T::Boolean
        const :unanswered, T::Array[ScopedDeclaration]
        const :orphans, T::Array[Dependency]

        # @return [Boolean] whether the lock answers the manifest exactly
        sig { returns(T::Boolean) }
        def none?
          unanswered.empty? && orphans.empty?
        end
      end

      # @param store [LockfileStore] the lock on disk
      # @param carryover [PinCarryover] the re-lock rule
      sig { params(store: LockfileStore, carryover: PinCarryover).void }
      def initialize(store:, carryover: PinCarryover.new)
        @store = store
        @carryover = carryover
      end

      # Re-lock the project: the lock on disk carried through the re-lock
      # rule against a resolution. Returns the lock to write and how it got
      # there; writes nothing, so the caller can finish the lock (an image's
      # digest is dev's, not the resolution's) before the store's `write`.
      #
      # @param declarations [Array<ScopedDeclaration>] every declaration the
      #   resolution answered — the project's and the integration needs'
      # @param resolved [Array<Dependency, Resolver::Unresolved>] the
      #   resolution's verdicts
      # @param unlock [UnlockSet] which declarations the author floats
      # @param match [PinService] reads the lock's pins against the
      #   declarations, under the schemes the resolution ran with
      # @return [PinCarryover::Outcome]
      # @raise [StandardError] the repository's failure for an unresolved
      #   declaration whose pin the lock cannot carry
      sig do
        params(
          declarations: T::Array[ScopedDeclaration],
          resolved: T::Array[Resolver::Verdict],
          unlock: UnlockSet,
          match: PinService,
        ).returns(PinCarryover::Outcome)
      end
      def relock(declarations:, resolved:, unlock:, match:)
        @carryover.apply(declarations:, previous: @store.read_for_relock, resolved:, unlock:, match:)
      end

      # Read the lock against the manifest: which of its declarations no
      # pin answers (PinService), and which pins no declaration asks for. A
      # pin an integration's manifest needs is asked for by any declaration
      # of that integration. A project never locked has every declaration
      # unanswered.
      #
      # @param declarations [Array<ScopedDeclaration>] the manifest's
      # @param match [PinService]
      # @return [Drift]
      # @raise [LockfileStore::RetiredBuildLockError] if build-deps.lock is still present
      sig { params(declarations: T::Array[ScopedDeclaration], match: PinService).returns(Drift) }
      def drift(declarations:, match:)
        lockfile = @store.read
        asks = declarations.each_with_object({}) { |decl, acc| acc[[decl.integration, decl.name]] ||= decl }
        integrations = declarations.map { |decl| decl.integration.to_s }.uniq

        Drift.new(
          locked: @store.exists?,
          unanswered: asks.values.reject do |decl|
            pin = lockfile.pin(decl.integration, decl.name)
            pin && match.satisfies?(pin, decl)
          end,
          orphans: lockfile.pins.reject do |pin|
            asks.key?([pin.integration, pin.name]) ||
              Array(pin.metadata[Dependency::NEEDED_BY]).map(&:to_s).intersect?(integrations)
          end,
        )
      end
    end
  end
end
