# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dev/deps/dependency"
require "dev/deps/lockfile_store"
require "dev/deps/repository"
require "dev/deps/resolver"
require_relative "closure"
require_relative "manifest"
require_relative "target"

module Dev
  module Lifecycle
    # The pins a build's archive exports to a consumer of the release, as
    # `release.json` records them (Manifest::Release::Export): the lock's
    # pins in the groups the build's target exports across the release
    # boundary (Closure#exports — its declaration's `exports:` and those
    # of the targets it builds on), each at the address its repository
    # read it from, at the version locked, with the targets its pin locks.
    #
    # Three kinds of pin never export, whatever group holds them: the
    # interpreters (a library does not pick its consumer's Ruby or Python
    # — docs/dependencies.md), the pins that install under one (gems, pip
    # pins: they go where their interpreter goes, and a consumer's closure
    # holding them without it is refused at load), and images (an image
    # is where a target runs, never part of any closure). The lock is
    # read when asked, not at load: `release <version> <target>` asks
    # once, after the build.
    class ExportedPins
      extend T::Sig

      # Asked while the graph the exports are read through is unbound (the
      # lock was unreadable at load).
      class UnresolvedGraphError < RuntimeError; end

      # The integrations whose pins stay out of every export: the tools
      # that install under an interpreter, the interpreters, and images.
      NEVER_EXPORTED = T.let(
        (Closure::INTERPRETER_OF.keys + Closure::INTERPRETER_OF.values + [Deps::Dependency::IMAGE_INTEGRATION]).freeze,
        T::Array[Symbol],
      )

      # @param closure [Closure, nil] the project's dependency graph; nil when the lock was unreadable
      # @param lock_store [Deps::LockfileStore] where the project's lock is read from
      # @param repositories [Hash{Symbol => Deps::Repository}] by integration, each reading a pin's address back
      sig do
        params(
          closure: T.nilable(Closure),
          lock_store: Deps::LockfileStore,
          repositories: T::Hash[Symbol, Deps::Repository],
        ).void
      end
      def initialize(closure:, lock_store:, repositories:)
        @closure = closure
        @lock_store = lock_store
        @repositories = repositories
      end

      # What +target+'s archive exports, in lock order. A versionless pin
      # (a cask) stays out: a consumer locks an export at its exact version,
      # and such a pin has none to lock.
      #
      # @param target [Target]
      # @return [Array<Manifest::Release::Export>]
      # @raise [UnresolvedGraphError]
      # @raise [Deps::LockfileStore::RetiredBuildLockError]
      # @raise [Closure::ForeignTargetError]
      sig { params(target: Target).returns(T::Array[Manifest::Release::Export]) }
      def exports(target)
        groups = closure!.exports(target)
        @lock_store.read.pins
          .select { |pin| groups.include?(pin.group) && !NEVER_EXPORTED.include?(pin.integration) && pin.version }
          .map { |pin| export_of(pin) }
      end

      private

      # @return [Closure]
      # @raise [UnresolvedGraphError]
      sig { returns(Closure) }
      def closure!
        @closure || raise(UnresolvedGraphError,
          "the targets' dependency graph is unbound: the lock could not be read against dev.yml — run `dev deps update`")
      end

      # @param pin [Deps::Dependency]
      # @return [Manifest::Release::Export] the pin at its address, version
      #   and locked targets, carrying what the consumer mints it from:
      #   source, digest and the integration's facts, less the placement
      #   and provenance the consumer's own walk restates
      sig { params(pin: Deps::Dependency).returns(Manifest::Release::Export) }
      def export_of(pin)
        targets = pin.metadata[Deps::Dependency::TARGETS]
        Manifest::Release::Export.new(
          address: @repositories.fetch(pin.integration).address_of(pin),
          version: pin.version,
          targets: targets ? targets.keys.map(&:to_s) : [],
          source: pin.source,
          digest: pin.hash,
          metadata: pin.metadata.reject { |key, _| Deps::Resolver::RESTATED_METADATA.include?(key) },
        )
      end
    end
  end
end
