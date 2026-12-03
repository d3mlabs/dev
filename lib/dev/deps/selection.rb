# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"
require_relative "dependency"

module Dev
  module Deps
    # The subset of the lock an install was asked for: the narrowing an
    # operator states on `dev deps install` and `dev up` — only these
    # groups, all but these groups, only these integrations — plus the
    # brew source switch that rides with it. One value, read once at the
    # command line and held by everything the ask reaches: the host's
    # install, the decision whether an environment's container is this
    # up's business at all, and the words the container's own install is
    # run with. The machine's axes (env, host) are not here: they are
    # detected where the install runs, never asked for.
    class Selection
      extend T::Sig
      include Dev::ValueEquality::Derived

      GROUP_FLAG = "--group"
      EXCEPT_FLAG = "--except"
      INTEGRATION_FLAG = "--integration"
      PINNED_TAPS_FLAG = "--pinned-taps"

      # @return [Array<Symbol>, nil] install only these groups; nil = every group
      sig { returns(T.nilable(T::Array[Symbol])) }
      attr_reader :groups

      # @return [Array<Symbol>] never install these groups
      sig { returns(T::Array[Symbol]) }
      attr_reader :except

      # @return [Array<Symbol>, nil] install only pins of these integrations,
      #   by lock key (e.g. [:brew]); nil = every integration
      sig { returns(T.nilable(T::Array[Symbol])) }
      attr_reader :integration_types

      # @return [Boolean] brew installs from taps checked out at the lock's commits
      sig { returns(T::Boolean) }
      attr_reader :pinned_taps

      # @param groups [Array<Symbol>, nil]
      # @param except [Array<Symbol>]
      # @param integration_types [Array<Symbol>, nil]
      # @param pinned_taps [Boolean]
      sig do
        params(
          groups: T.nilable(T::Array[Symbol]), except: T::Array[Symbol],
          integration_types: T.nilable(T::Array[Symbol]), pinned_taps: T::Boolean,
        ).void
      end
      def initialize(groups: nil, except: [], integration_types: nil, pinned_taps: false)
        @groups = groups
        @except = except
        @integration_types = integration_types
        @pinned_taps = pinned_taps
      end

      # Whether the pin is inside the ask, on the axes an operator names.
      #
      # @param dep [Dependency] a lock pin
      # @return [Boolean]
      sig { params(dep: Dependency).returns(T::Boolean) }
      def covers?(dep)
        (groups.nil? || T.must(groups).include?(dep.group)) &&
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
      # on the same ask (the container's) is handed.
      #
      # @return [Array<String>]
      sig { returns(T::Array[String]) }
      def argv
        words = T.let([], T::Array[String])
        (groups || []).each { |group| words.push(GROUP_FLAG, group.to_s) }
        except.each { |group| words.push(EXCEPT_FLAG, group.to_s) }
        (integration_types || []).each { |type| words.push(INTEGRATION_FLAG, type.to_s) }
        words << PINNED_TAPS_FLAG if pinned_taps
        words
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [groups, except, integration_types, pinned_taps]
      end

      # The whole lock.
      ALL = T.let(new.freeze, Selection)
    end
  end
end
