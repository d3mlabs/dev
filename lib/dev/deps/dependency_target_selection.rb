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
    # answers), or what a dev.yml target in the ask builds for
    # (Demand#platforms: the named targets' platforms, or every declared
    # target's when nothing was named). A target wanted here for another
    # reason is named: `dev up --target <t>` for one that builds for it.
    #
    # One value per install, composed where the machine's axes are read
    # (Cli::LockInstaller) and handed to the integrations whose pins lock
    # several targets; it reads the target, never the forge's spelling of
    # it, so the same rule serves every integration.
    class DependencyTargetSelection
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [Array<Lifecycle::Platform>] the platforms a platform-bound
      #   target is fetched for, the executing one first
      sig { returns(T::Array[Lifecycle::Platform]) }
      attr_reader :platforms

      class << self
        extend T::Sig

        # The selection of one install: what this environment executes,
        # then what the ask's targets build for.
        #
        # @param executes [Lifecycle::Platform] the platform this environment executes
        # @param demand [Demand] what the ask's targets demand of the lock
        # @return [DependencyTargetSelection]
        sig { params(executes: Lifecycle::Platform, demand: Demand).returns(DependencyTargetSelection) }
        def for(executes:, demand:)
          new(platforms: [executes, *demand.platforms])
        end
      end

      # @param platforms [Array<Lifecycle::Platform>]
      sig { params(platforms: T::Array[Lifecycle::Platform]).void }
      def initialize(platforms:)
        @platforms = T.let(platforms.uniq.freeze, T::Array[Lifecycle::Platform])
        freeze
      end

      # Whether the install fetches +target+: always for one with no
      # platform, else when its platform is one of the selection's.
      #
      # @param target [DependencyTarget] one of a pin's locked targets
      # @return [Boolean]
      sig { params(target: DependencyTarget).returns(T::Boolean) }
      def fetches?(target)
        platform = target.platform
        platform.nil? || @platforms.include?(platform)
      end

      # The selection restated, for the line that says what was left: the
      # platform ids, in order ("linux64, win64").
      #
      # @return [String]
      sig { returns(String) }
      def to_s
        @platforms.map(&:serialize).join(", ")
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@platforms]
      end

      # Every target, whatever its platform: the whole lock, where no
      # environment is read (an integration built outside an install).
      ALL = T.let(new(platforms: Lifecycle::Platform.values).freeze, DependencyTargetSelection)
    end
  end
end
