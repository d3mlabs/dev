# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"
require_relative "demand"
require_relative "dependency"

module Dev
  module Deps
    # The subset of the lock an install was asked for: the narrowing an
    # operator states on `dev deps install` and `dev up` — only these
    # groups, all but these groups, only these integrations, what these
    # targets demand — plus the brew source switch that rides with it. One
    # value, read once at the command line and held by everything the ask
    # reaches: the host's install, the decision whether an environment's
    # container is this up's business at all, and the words the
    # container's own install is run with. The machine's axes (env, host)
    # are not here: they are detected where the install runs, never asked
    # for.
    #
    # A target is a name the lock cannot read: `targets` holds the words as
    # given, for the restatement, and `demand` what the shell resolved them
    # to against the project's graph and placements (Cli::TargetDemand) —
    # the groups their closures name, the image pins they are placed in
    # and the platforms they build for, which say which of a pin's own
    # targets the install fetches (DependencyTargetSelection). Naming
    # targets narrows the ask as naming groups does: with no `--group`
    # beside them, only what they demand installs.
    class Selection
      extend T::Sig
      include Dev::ValueEquality::Derived

      GROUP_FLAG = "--group"
      EXCEPT_FLAG = "--except"
      INTEGRATION_FLAG = "--integration"
      TARGET_FLAG = "--target"
      PINNED_TAPS_FLAG = "--pinned-taps"

      # @return [Array<Symbol>, nil] install only these groups; nil = every
      #   group, unless targets narrow the ask
      sig { returns(T.nilable(T::Array[Symbol])) }
      attr_reader :groups

      # @return [Array<Symbol>] never install these groups
      sig { returns(T::Array[Symbol]) }
      attr_reader :except

      # @return [Array<Symbol>, nil] install only pins of these integrations,
      #   by lock key (e.g. [:brew]); nil = every integration
      sig { returns(T.nilable(T::Array[Symbol])) }
      attr_reader :integration_types

      # @return [Array<String>] the `--target` words, as given
      sig { returns(T::Array[String]) }
      attr_reader :targets

      # @return [Demand] what the targets demand of the lock; without
      #   targets, only the platforms every declared target builds for
      sig { returns(Demand) }
      attr_reader :demand

      # @return [Boolean] brew installs from taps checked out at the lock's commits
      sig { returns(T::Boolean) }
      attr_reader :pinned_taps

      # @param groups [Array<Symbol>, nil]
      # @param except [Array<Symbol>]
      # @param integration_types [Array<Symbol>, nil]
      # @param targets [Array<String>] the `--target` words
      # @param demand [Demand] what the targets resolved to
      # @param pinned_taps [Boolean]
      sig do
        params(
          groups: T.nilable(T::Array[Symbol]), except: T::Array[Symbol], integration_types: T.nilable(T::Array[Symbol]),
          targets: T::Array[String], demand: Demand, pinned_taps: T::Boolean,
        ).void
      end
      def initialize(groups: nil, except: [], integration_types: nil, targets: [], demand: Demand::NONE, pinned_taps: false)
        @groups = groups
        @except = except
        @integration_types = integration_types
        @targets = targets
        @demand = demand
        @pinned_taps = pinned_taps
      end

      # Whether the pin is inside the ask, on the axes an operator names:
      # its group among the ones asked for or demanded by a target (every
      # group when neither was named), not excepted, its integration kept.
      #
      # @param dep [Dependency] a lock pin
      # @return [Boolean]
      sig { params(dep: Dependency).returns(T::Boolean) }
      def covers?(dep)
        admitted?(dep) &&
          !except.include?(dep.group) &&
          (integration_types.nil? || T.must(integration_types).include?(dep.integration))
      end

      # Whether anything was asked for short of the whole lock.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def narrowed?
        !argv.empty?
      end

      # The ask restated as the install's flags — what a second install run
      # on the same ask (the container's) is handed. A target is restated
      # by its name, never by what it resolved to: the second install
      # resolves it against the same dev.yml and lock.
      #
      # @return [Array<String>]
      sig { returns(T::Array[String]) }
      def argv
        words = T.let([], T::Array[String])
        targets.each { |target| words.push(TARGET_FLAG, target) }
        (groups || []).each { |group| words.push(GROUP_FLAG, group.to_s) }
        except.each { |group| words.push(EXCEPT_FLAG, group.to_s) }
        (integration_types || []).each { |type| words.push(INTEGRATION_FLAG, type.to_s) }
        words << PINNED_TAPS_FLAG if pinned_taps
        words
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [groups, except, integration_types, targets, demand, pinned_taps]
      end

      # The whole lock.
      ALL = T.let(new.freeze, Selection)

      private

      # Whether the pin's group is asked for: every group when neither
      # `--group` nor `--target` narrowed the ask; otherwise a named group,
      # or what a target demands.
      #
      # @param dep [Dependency]
      # @return [Boolean]
      sig { params(dep: Dependency).returns(T::Boolean) }
      def admitted?(dep)
        return true if groups.nil? && targets.empty?

        (groups || []).include?(dep.group) || demand.covers?(dep)
      end
    end
  end
end
