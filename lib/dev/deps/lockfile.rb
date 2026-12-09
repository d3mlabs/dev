# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"
require_relative "dependency"
require_relative "environment"
require_relative "package_id"
require_relative "selection"

module Dev
  module Deps
    # The lock: the pins a resolution produced, and nothing else. A value —
    # two locks with the same pins are the same lock, whatever file either
    # came from. The questions a consumer asks of a lock are answered here,
    # so no caller filters pins by hand; reading and writing the file is
    # LockfileStore's.
    #
    # The lock knows nothing of the manifest it was resolved from: whether
    # it still satisfies the manifest's declarations is a question over
    # both, asked of LockfileStore, never recorded in either.
    class Lockfile
      extend T::Sig
      include Dev::ValueEquality::Derived

      IMAGE_INTEGRATION = Dependency::IMAGE_INTEGRATION

      # @param pins [Array<Dependency>] in lock order
      sig { params(pins: T::Array[Dependency]).void }
      def initialize(pins)
        @pins = T.let(pins.freeze, T::Array[Dependency])
      end

      # @return [Array<Dependency>] every pin, in lock order
      sig { returns(T::Array[Dependency]) }
      attr_reader :pins

      # The lock of a project that declares nothing.
      EMPTY = T.let(new([]).freeze, Lockfile)

      # @return [Boolean] whether the lock pins nothing
      sig { returns(T::Boolean) }
      def empty?
        @pins.empty?
      end

      # The pins of one integration, in lock order.
      #
      # @param integration [Symbol] the integration's name (:brew, :image, …)
      # @return [Array<Dependency>]
      sig { params(integration: Symbol).returns(T::Array[Dependency]) }
      def of(integration)
        @pins.select { |pin| pin.integration == integration }
      end

      # The lock's image pins: the build environments it pins.
      #
      # @return [Array<Dependency>]
      sig { returns(T::Array[Dependency]) }
      def images
        of(IMAGE_INTEGRATION)
      end

      # The groups the lock pins anything in, in first-pinned order — what a
      # `deps:` or `exports:` name in dev.yml may name — each to the kinds
      # of pin it holds, the integrations of its pins each once: what the
      # dependency graph (Lifecycle::Closure) reads to admit a name, and to
      # know that a group's pip pins want a python in the same closure. A
      # group declared empty, or never declared, is not here.
      #
      # @return [Hash{Symbol => Array<Symbol>}]
      sig { returns(T::Hash[Symbol, T::Array[Symbol]]) }
      def integrations_by_group
        @pins.group_by(&:group).transform_values { |pins| pins.map(&:integration).uniq }
      end

      # Where each group the lock pins anything in exists, in first-pinned
      # order — what a `deps:` name is checked against where its target is
      # placed. A group exists in an environment when a pin of it is
      # installed there: everywhere (nil) once any of its pins is universal
      # (Dependency#environments), else in the union of the environments
      # its pins are held in. A group never declared is not here.
      #
      # @return [Hash{Symbol => Set<Environment>, nil}]
      sig { returns(T::Hash[Symbol, T.nilable(T::Set[Environment])]) }
      def environments_by_group
        @pins.group_by(&:group).transform_values do |pins|
          held = pins.map(&:environments)
          held.include?(nil) ? nil : held.compact.reduce(Set.new, :|)
        end
      end

      # One pin by its identity — the lock's key.
      #
      # @param id [PackageId]
      # @return [Dependency, nil] nil when the lock has no such pin
      sig { params(id: PackageId).returns(T.nilable(Dependency)) }
      def pin(id)
        @pins.find { |candidate| candidate.id == id }
      end

      # The pins no re-lock can keep (Dependency#unkeepable?): a version with
      # no source its service would return exactly that version for.
      #
      # @return [Array<Dependency>]
      sig { returns(T::Array[Dependency]) }
      def unkeepable
        @pins.select(&:unkeepable?)
      end

      # The pins an install with these parameters attempts — the one
      # implementation of selection, shared by the Installer and by callers
      # that must know the selection before installing.
      #
      # env/host: a pin without the axis in its metadata installs everywhere;
      # a pin with it only where the detected value matches (the Mac editor
      # never downloads on Linux CI, the Linux engine never on a Mac). No
      # detected value (nil) disables the axis. The selection is the
      # operator's ask on the other axes — groups, integrations
      # (Selection#covers?).
      #
      # @param env [String, nil] environment name ("dev" / "ci")
      # @param host [String, nil] detected host OS ("darwin" / "linux")
      # @param environment [Environment, nil] the environment the install
      #   runs in — the image this machine was provisioned from or runs a
      #   container of, else its OS's host; a pin is kept when it is held
      #   there (Dependency#held_in?). nil keeps every pin.
      # @param selection [Selection] groups and integrations to keep
      # @return [Array<Dependency>] in lock order
      sig do
        params(
          env: T.nilable(String),
          host: T.nilable(String),
          environment: T.nilable(Environment),
          selection: Selection,
        ).returns(T::Array[Dependency])
      end
      def installable(env: nil, host: nil, environment: nil, selection: Selection::ALL)
        @pins.select do |pin|
          matches_scope?(pin.metadata["env"], env) &&
            matches_scope?(pin.metadata["host"], host) &&
            (environment.nil? || pin.held_in?(environment)) &&
            selection.covers?(pin)
        end
      end

      # Identity is what the lock records of each pin, as a set keyed by
      # integration and name: a pin's `rule` and `post_install` are the
      # resolution's, never written, and the file's order is the writer's,
      # so a lock read back equals the lock that was written. (Dependency
      # itself cannot be a member: its `hash` member — the integrity hash —
      # shadows Data#hash.)
      #
      # @return [Array]
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        recorded = @pins.map { |pin| [pin.integration.to_s, pin.name, pin.group, pin.version, pin.hash, pin.source, pin.metadata] }
        [recorded.sort_by { |integration, name, *_| [integration, name] }]
      end

      private

      # @param declared [String, nil] the pin's metadata value for the axis
      # @param detected [String, nil] the axis value for this install
      # @return [Boolean]
      sig { params(declared: T.untyped, detected: T.nilable(String)).returns(T::Boolean) }
      def matches_scope?(declared, detected)
        detected.nil? || declared.nil? || declared == detected
      end
    end
  end
end
