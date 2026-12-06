# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"
require_relative "dependency"
require_relative "package_id"

module Dev
  module Deps
    # What a set of targets asks of the lock: the groups whose pins install
    # before a verb acts on one of them, and the pins admitted by identity
    # beside those groups — the environment images the targets are placed
    # in, which a `dev up` for the targets must pull whatever group their
    # block put them in. An image enters a demand that way only: it is
    # where a target runs, not something a target consumes, so a group in
    # the closure never carries the image pinned beside its tools — a
    # host-placed check naming the root group for its Python does not pull
    # the project's container. The lock knows no target: a demand is
    # resolved from the project's dependency graph and placements by the
    # shell (Cli::TargetDemand) and arrives here as the two lists, which is
    # all a Selection needs to answer whether a pin is inside the ask.
    class Demand
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [Array<Symbol>] the groups whose pins are demanded
      sig { returns(T::Array[Symbol]) }
      attr_reader :groups

      # @return [Array<PackageId>] pins demanded by identity, whatever their group
      sig { returns(T::Array[PackageId]) }
      attr_reader :pins

      # @param groups [Array<Symbol>]
      # @param pins [Array<PackageId>]
      sig { params(groups: T::Array[Symbol], pins: T::Array[PackageId]).void }
      def initialize(groups: [], pins: [])
        @groups = T.let(groups.uniq.freeze, T::Array[Symbol])
        @pins = T.let(pins.uniq.freeze, T::Array[PackageId])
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
        @groups.empty? && @pins.empty?
      end

      # The union of two demands, each list in first-seen order.
      #
      # @param other [Demand]
      # @return [Demand]
      sig { params(other: Demand).returns(Demand) }
      def |(other)
        Demand.new(groups: @groups + other.groups, pins: @pins + other.pins)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@groups, @pins]
      end

      # Nothing demanded: what a selection with no `--target` carries.
      NONE = T.let(new.freeze, Demand)
    end
  end
end
