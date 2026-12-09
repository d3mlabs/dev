# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dev/lifecycle/platform"
require_relative "../value_equality"
require_relative "dependency"
require_relative "package_id"

module Dev
  module Deps
    # What a set of targets asks of the lock: the groups whose pins install
    # before a verb acts on one of them — each with the platforms its pins
    # are fetched for, the platform of the target consuming the group: the
    # demanding target's own for its `deps:`, the exporter's for a group
    # reached along a `depends_on:` edge, since the stage reached along
    # the edge was built there — the pins admitted by identity beside
    # those groups — the environment images the targets are placed in,
    # which a `dev up` for the targets must pull whatever group their
    # block put them in — and the platforms every demanded pin is fetched
    # for whatever its group, which the whole-lock ask carries: every
    # declared target's, with no group demanded. An image enters a demand
    # by identity only: it is where a target runs, not something a target
    # consumes, so a group in the closure never carries the image pinned
    # beside its tools — a host-placed check naming the root group for its
    # Python does not pull the project's container. The lock knows no
    # target: a demand is resolved from the project's dependency graph and
    # placements by the shell (Cli::TargetDemand) and arrives here as the
    # three lists, which is all a Selection needs to answer whether a pin
    # is inside the ask, and all an install needs to decide which of the
    # pin's targets it fetches (DependencyTargetSelection).
    class Demand
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [Hash{Symbol => Array<Lifecycle::Platform>}] the groups
      #   whose pins are demanded, each to the platforms its pins are
      #   fetched for beside what the install executes
      sig { returns(T::Hash[Symbol, T::Array[Lifecycle::Platform]]) }
      attr_reader :groups

      # @return [Array<PackageId>] pins demanded by identity, whatever their group
      sig { returns(T::Array[PackageId]) }
      attr_reader :pins

      # @return [Array<Lifecycle::Platform>] the platforms every demanded
      #   pin is fetched for, whatever its group — the whole-lock ask's
      sig { returns(T::Array[Lifecycle::Platform]) }
      attr_reader :platforms

      # @param groups [Hash{Symbol => Array<Lifecycle::Platform>}]
      # @param pins [Array<PackageId>]
      # @param platforms [Array<Lifecycle::Platform>]
      sig do
        params(
          groups: T::Hash[Symbol, T::Array[Lifecycle::Platform]], pins: T::Array[PackageId], platforms: T::Array[Lifecycle::Platform],
        ).void
      end
      def initialize(groups: {}, pins: [], platforms: [])
        @groups = T.let(groups.transform_values { |at| at.uniq.freeze }.freeze, T::Hash[Symbol, T::Array[Lifecycle::Platform]])
        @pins = T.let(pins.uniq.freeze, T::Array[PackageId])
        @platforms = T.let(platforms.uniq.freeze, T::Array[Lifecycle::Platform])
        freeze
      end

      # Whether the pin is demanded: named by identity, or — for any pin
      # but an image — of a demanded group.
      #
      # @param dep [Dependency] a lock pin
      # @return [Boolean]
      sig { params(dep: Dependency).returns(T::Boolean) }
      def covers?(dep)
        return true if @pins.include?(dep.id)
        return false if dep.integration == Dependency::IMAGE_INTEGRATION

        @groups.key?(dep.group)
      end

      # The platforms a pin of +group+ is fetched for beside what the
      # install executes: every demanded pin's, then the group's own.
      #
      # @param group [Symbol] a lock group
      # @return [Array<Lifecycle::Platform>] each once, in first-seen order
      sig { params(group: Symbol).returns(T::Array[Lifecycle::Platform]) }
      def platforms_for(group)
        (@platforms + @groups.fetch(group, [])).uniq
      end

      # Whether nothing is demanded.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def empty?
        @groups.empty? && @pins.empty? && @platforms.empty?
      end

      # The union of two demands, each list in first-seen order; a group
      # both demand carries both sides' platforms.
      #
      # @param other [Demand]
      # @return [Demand]
      sig { params(other: Demand).returns(Demand) }
      def |(other)
        Demand.new(
          groups: @groups.merge(other.groups) { |_group, ours, theirs| ours + theirs },
          pins: @pins + other.pins,
          platforms: @platforms + other.platforms,
        )
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@groups, @pins, @platforms]
      end

      # Nothing demanded: what a selection with no `--target` carries on a
      # project that declares no targets.
      NONE = T.let(new.freeze, Demand)
    end
  end
end
