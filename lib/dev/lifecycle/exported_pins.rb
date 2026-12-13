# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dev/deps/admission"
require "dev/deps/dependency"
require "dev/deps/integration_kind"
require "dev/deps/lockfile_store"
require "dev/deps/repository"
require "dev/deps/resolver"
require_relative "closure"
require_relative "manifest"
require_relative "target"

module Dev
  module Lifecycle
    # The pins a build's archive exports to a consumer of the release, as
    # `release.json` records them (Deps::PublishedPin): the lock's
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
    #
    # Apart from its exports, a build's archive carries the tooling of
    # the integrations its target `carries:` (dev#916): the pins of the
    # groups each carried target exports, under those groups
    # (Manifest::Release::CarriedExports). A carried pin keeps its
    # placement — the installed dev's needs table is built from it, and
    # a tool held on one host installs on that host alone — where an
    # export sheds what the consumer's own walk restates.
    #
    # And it records what its build installs (#deps): the pins of the
    # target's closure, whole, for a publisher whose destination installs
    # the archive's runtime beside it — a brew formula's `depends_on` and
    # `resource` blocks. Interpreters and gems are in: they are the
    # runtime. Images stay out (a place, not a package), as does any pin
    # without a version.
    class ExportedPins
      extend T::Sig

      # Asked while the graph the exports are read through is unbound (the
      # lock was unreadable at load).
      class UnresolvedGraphError < RuntimeError; end

      # @param closure [Closure, nil] the project's dependency graph; nil when the lock was unreadable
      # @param lock_store [Deps::LockfileStore] where the project's lock is read from
      # @param repositories [Hash{Symbol => Deps::Repository}] by integration, each reading a pin's address back
      # @param kinds [Hash{Symbol => Deps::IntegrationKind}] integration → what its pins are
      #   (Deps::Registry.kinds): packages export, nothing else does; images never install
      sig do
        params(
          closure: T.nilable(Closure),
          lock_store: Deps::LockfileStore,
          repositories: T::Hash[Symbol, Deps::Repository],
          kinds: T::Hash[Symbol, Deps::IntegrationKind],
        ).void
      end
      def initialize(closure:, lock_store:, repositories:, kinds:)
        @closure = closure
        @lock_store = lock_store
        @repositories = repositories
        @kinds = kinds
      end

      # What +target+'s archive exports, in lock order. A cask exports
      # without a version: Homebrew names none, so a consumer takes the
      # name as the whole coordinate, as the cask's own universe does.
      #
      # @param target [Target]
      # @return [Array<Deps::PublishedPin>]
      # @raise [UnresolvedGraphError]
      # @raise [Closure::ForeignTargetError]
      sig { params(target: Target).returns(T::Array[Deps::PublishedPin]) }
      def exports(target)
        groups = closure!.exports(target)
        @lock_store.read.pins
          .select { |pin| groups.include?(pin.group) && exported?(pin) }
          .map { |pin| export_of(pin) }
      end

      # What +target+'s archive carries for the integrations: for each
      # target it `carries:`, the pins of the groups that target exports,
      # under their groups, in lock order. Carried pins are the lock's
      # whole, placement included.
      #
      # @param target [Target]
      # @return [Manifest::Release::CarriedExports]
      # @raise [UnresolvedGraphError]
      # @raise [Deps::LockfileStore::RetiredBuildLockError]
      # @raise [Closure::ForeignTargetError]
      sig { params(target: Target).returns(Manifest::Release::CarriedExports) }
      def carries(target)
        closure = closure!
        groups = closure.carries(target).flat_map { |carried| closure.exports(carried) }.uniq
        return Manifest::Release::CarriedExports.none if groups.empty?

        pins = @lock_store.read.pins.select { |pin| groups.include?(pin.group) && exported?(pin) && pin.version }
        Manifest::Release::CarriedExports.new(
          groups.filter_map do |group|
            held = pins.select { |pin| pin.group == group }
            [group, held.map { |pin| export_of(pin, restate: false) }] unless held.empty?
          end.to_h,
        )
      end

      # What +target+'s build installs: the pins of its closure
      # (Closure#groups), whole, in lock order.
      #
      # @param target [Target]
      # @return [Array<Deps::PublishedPin>]
      # @raise [UnresolvedGraphError]
      # @raise [Deps::LockfileStore::RetiredBuildLockError]
      # @raise [Closure::ForeignTargetError]
      sig { params(target: Target).returns(T::Array[Deps::PublishedPin]) }
      def deps(target)
        groups = closure!.groups(target)
        return [] if groups.empty?

        @lock_store.read.pins
          .select { |pin| groups.include?(pin.group) && installed?(pin) && pin.version }
          .map { |pin| export_of(pin, restate: false) }
      end

      private

      # @return [Closure]
      # @raise [UnresolvedGraphError]
      sig { returns(Closure) }
      def closure!
        @closure || raise(UnresolvedGraphError,
          "the targets' dependency graph is unbound: the lock could not be read against dev.yml — run `dev deps update`")
      end

      # Whether a pin crosses a release boundary: a package's does; an
      # interpreter's, a tool's under one and an image's never — a library
      # does not pick its consumer's Ruby, and an image is a place.
      #
      # @param pin [Deps::Dependency]
      # @return [Boolean]
      sig { params(pin: Deps::Dependency).returns(T::Boolean) }
      def exported?(pin)
        case kind = kind_of(pin)
        when Deps::IntegrationKind::Package then true
        when Deps::IntegrationKind::Interpreter, Deps::IntegrationKind::UnderInterpreter, Deps::IntegrationKind::Image then false
        else T.absurd(kind)
        end
      end

      # Whether a destination installing the archive installs a pin: every
      # kind but an image, which is where a target runs, not what it
      # consumes — the interpreters and the gems under them too, since the
      # destination installs the archive's runtime.
      #
      # @param pin [Deps::Dependency]
      # @return [Boolean]
      sig { params(pin: Deps::Dependency).returns(T::Boolean) }
      def installed?(pin)
        case kind = kind_of(pin)
        when Deps::IntegrationKind::Image then false
        when Deps::IntegrationKind::Package, Deps::IntegrationKind::Interpreter, Deps::IntegrationKind::UnderInterpreter then true
        else T.absurd(kind)
        end
      end

      # @param pin [Deps::Dependency]
      # @return [Deps::IntegrationKind] what the pin's integration's pins are
      sig { params(pin: Deps::Dependency).returns(Deps::IntegrationKind) }
      def kind_of(pin)
        @kinds.fetch(pin.integration, Deps::IntegrationKind::DEFAULT)
      end

      # @param pin [Deps::Dependency]
      # @param restate [Boolean] whether the consumer's own walk restates
      #   the pin's placement and admissions (an export: shed them) or the
      #   pin travels whole (a carried pin: keep them, the admissions as
      #   the lock spells them)
      # @return [Deps::PublishedPin] the pin at its address, version
      #   and locked targets, carrying what the consumer mints it from:
      #   source, digest and the integration's facts
      sig { params(pin: Deps::Dependency, restate: T::Boolean).returns(Deps::PublishedPin) }
      def export_of(pin, restate: true)
        targets = pin.metadata[Deps::Dependency::TARGETS]
        metadata = if restate
          pin.metadata.reject { |key, _| Deps::Resolver::RESTATED_METADATA.include?(key) }
        else
          pin.metadata.merge(Deps::Admission.serialize(pin.admissions))
        end
        Deps::PublishedPin.new(
          address: @repositories.fetch(pin.integration).address_of(pin),
          version: pin.version,
          targets: targets ? targets.keys.map(&:to_s) : [],
          source: pin.source,
          digest: pin.hash,
          metadata:,
        )
      end
    end
  end
end
