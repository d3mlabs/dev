# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dev/lifecycle/platform"
require_relative "../value_equality"
require_relative "demand"
require_relative "dependency_target"

module Dev
  module Deps
    # Which of a pin's locked targets an install fetches. The lock is
    # universal — every target the row locks is in it with its hash, on
    # every machine — and the install selects: a target with nothing
    # platform-specific is fetched everywhere; a platform-bound one where
    # its platform is what this environment executes (the host's own, or
    # the image's OS inside a container — what `EnvironmentImage#executes?`
    # answers), what the whole ask builds for (Demand#platforms: every
    # declared target's when nothing was named), or what the pin's group
    # is consumed for (Demand#groups: the named target's own platform for
    # its `deps:`, the exporter's for a group reached along a `depends_on:`
    # edge — the pak tool's runtime pins at the tool's platform, not the
    # build's that runs it). A target wanted here for another reason is
    # named: `dev up --target <t>` for one that builds for it.
    #
    # One value per install, composed where the machine's axes are read
    # (Cli::LockInstaller) and handed to the integrations whose pins lock
    # several targets; it reads the target and the pin's group, never the
    # forge's spelling of either, so the same rule serves every
    # integration.
    class DependencyTargetSelection
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [Array<Lifecycle::Platform>] the platforms every pin's
      #   platform-bound target is fetched for, the executing one first
      sig { returns(T::Array[Lifecycle::Platform]) }
      attr_reader :platforms

      # @return [Hash{Symbol => Array<Lifecycle::Platform>}] the platforms
      #   a group's pins are fetched for beside #platforms
      sig { returns(T::Hash[Symbol, T::Array[Lifecycle::Platform]]) }
      attr_reader :groups

      class << self
        extend T::Sig

        # The selection of one install: what this environment executes,
        # then what the ask builds for, whole and per group.
        #
        # @param executes [Lifecycle::Platform] the platform this environment executes
        # @param demand [Demand] what the ask's targets demand of the lock
        # @return [DependencyTargetSelection]
        sig { params(executes: Lifecycle::Platform, demand: Demand).returns(DependencyTargetSelection) }
        def for(executes:, demand:)
          new(platforms: [executes, *demand.platforms], groups: demand.groups)
        end
      end

      # @param platforms [Array<Lifecycle::Platform>]
      # @param groups [Hash{Symbol => Array<Lifecycle::Platform>}]
      sig { params(platforms: T::Array[Lifecycle::Platform], groups: T::Hash[Symbol, T::Array[Lifecycle::Platform]]).void }
      def initialize(platforms:, groups: {})
        @platforms = T.let(platforms.uniq.freeze, T::Array[Lifecycle::Platform])
        @groups = T.let(groups.transform_values { |at| at.uniq.freeze }.freeze, T::Hash[Symbol, T::Array[Lifecycle::Platform]])
        freeze
      end

      # Whether the install fetches +target+ of a pin in +group+: always
      # for one with no platform, else when its platform is one the
      # group's targets are fetched for.
      #
      # @param target [DependencyTarget] one of a pin's locked targets
      # @param group [Symbol] the pin's lock group
      # @return [Boolean]
      sig { params(target: DependencyTarget, group: Symbol).returns(T::Boolean) }
      def fetches?(target, group:)
        platform = target.platform
        platform.nil? || platforms_for(group).include?(platform)
      end

      # The platforms a pin of +group+ has its platform-bound targets
      # fetched for: every pin's, then the group's own — what the line
      # that says what an install left restates.
      #
      # @param group [Symbol] a lock group
      # @return [Array<Lifecycle::Platform>] each once, in that order
      sig { params(group: Symbol).returns(T::Array[Lifecycle::Platform]) }
      def platforms_for(group)
        (@platforms + @groups.fetch(group, [])).uniq
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@platforms, @groups]
      end

      # Every target, whatever its platform: the whole lock, where no
      # environment is read (an integration built outside an install).
      ALL = T.let(new(platforms: Lifecycle::Platform.values).freeze, DependencyTargetSelection)
    end
  end
end
