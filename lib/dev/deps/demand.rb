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
    # before a verb acts on one of them, the pins admitted by identity
    # beside those groups — the environment images the targets are placed
    # in, which a `dev up` for the targets must pull whatever group their
    # block put them in — and the platforms the targets build for, which
    # say which of a pin's dependency targets are fetched for them. An
    # image enters a demand by identity only: it is where a target runs,
    # not something a target consumes, so a group in the closure never
    # carries the image pinned beside its tools — a host-placed check
    # naming the root group for its Python does not pull the project's
    # container. The lock knows no target: a demand is resolved from the
    # project's dependency graph and placements by the shell
    # (Cli::TargetDemand) and arrives here as the three lists, which is
    # all a Selection needs to answer whether a pin is inside the ask, and
    # all an install needs to decide which of the pin's targets it fetches
    # (DependencyTargetSelection).
    class Demand
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [Array<Symbol>] the groups whose pins are demanded
      sig { returns(T::Array[Symbol]) }
      attr_reader :groups

      # @return [Array<PackageId>] pins demanded by identity, whatever their group
      sig { returns(T::Array[PackageId]) }
      attr_reader :pins

      # @return [Array<Lifecycle::Platform>] the platforms the demanding
      #   targets build for — a pin's dependency target of one of them is
      #   fetched for the ask
      sig { returns(T::Array[Lifecycle::Platform]) }
      attr_reader :platforms

      # @param groups [Array<Symbol>]
      # @param pins [Array<PackageId>]
      # @param platforms [Array<Lifecycle::Platform>]
      sig { params(groups: T::Array[Symbol], pins: T::Array[PackageId], platforms: T::Array[Lifecycle::Platform]).void }
      def initialize(groups: [], pins: [], platforms: [])
        @groups = T.let(groups.uniq.freeze, T::Array[Symbol])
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

        @groups.include?(dep.group)
      end

      # Whether nothing is demanded.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def empty?
        @groups.empty? && @pins.empty? && @platforms.empty?
      end

      # The union of two demands, each list in first-seen order.
      #
      # @param other [Demand]
      # @return [Demand]
      sig { params(other: Demand).returns(Demand) }
      def |(other)
        Demand.new(groups: @groups + other.groups, pins: @pins + other.pins, platforms: @platforms + other.platforms)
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
