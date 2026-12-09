# typed: strict
# frozen_string_literal: true

require "dev/deps/environment"
require "dev/lifecycle"
require_relative "placement"
require_relative "target_placement"

module Dev
  module Cli
    # The composition root's check that follows binding: every group a
    # target's `deps:` names exists where the target is placed. A
    # `deps: [g]` installs group `g`'s rows inside the target's environment
    # block plus `g`'s universal rows (Deps::Lockfile#installable keeps the
    # pins the installing environment holds), so a group whose every row
    # is inside other environments' blocks would install nothing for the
    # target — a silent miss at build time, refused here at load instead,
    # naming the group, the target and the environments that hold it.
    #
    # Only `deps:` is checked: `exports:` alone is an INTERFACE group,
    # installed where the consumer is placed, and a group reached along a
    # `depends_on:` edge was installed where the dependency built — the
    # machine's one data root makes its stage visible across environments.
    #
    # Where a target is placed is its bound placement: the image by name,
    # or the host — of the OS that produces the target's platform natively
    # (a `macos` target on `environment: host` lands on a Mac), or of
    # either OS for a platform-less target, since the same dev.yml must
    # load on every machine and this one's OS never decides.
    class DepsPlacementCheck
      extend T::Sig

      # `deps:` names a group every pin of which is held in environments
      # other than the target's.
      class GroupHeldElsewhereError < ArgumentError; end

      # @param group_environments [Hash{Symbol => Set<Deps::Environment>, nil}]
      #   where each group the lock pins in exists; nil for everywhere
      #   (Deps::Lockfile#environments_by_group)
      sig { params(group_environments: T::Hash[Symbol, T.nilable(T::Set[Deps::Environment])]).void }
      def initialize(group_environments:)
        @group_environments = group_environments
      end

      # Check every bound target's `deps:` against its placement, per
      # platform (configs share a platform's edges and its placement).
      #
      # @param placements [Hash{String => TargetPlacement}] the bound targets, by declaration name
      # @return [void]
      # @raise [GroupHeldElsewhereError] the first group found held only elsewhere
      sig { params(placements: T::Hash[String, TargetPlacement]).void }
      def check!(placements)
        placements.each_value do |bound|
          bound.placements.each do |platform, placement|
            landing = environments_of(placement, platform)
            # A host target of a platform no host dev runs on produces
            # lands nowhere; there is nothing to check it against.
            next if landing.empty?

            bound.declaration.edges_for(platform).deps.each do |group|
              assert_exists!(group, landing, subject: [bound.declaration.name, platform&.serialize].compact.join("-"))
            end
          end
        end
      end

      private

      # @param group [Symbol] a group `deps:` names
      # @param landing [Array<Deps::Environment>] where the target may land
      # @param subject [String] `<target>[-<platform>]`, for the message
      # @return [void]
      # @raise [GroupHeldElsewhereError]
      sig { params(group: Symbol, landing: T::Array[Deps::Environment], subject: String).void }
      def assert_exists!(group, landing, subject:)
        # nil: a universal row, or a group the lock does not pin — the
        # latter is Lifecycle::Closure's refusal, raised before this check.
        held = @group_environments.fetch(group, nil)
        return if held.nil? || landing.any? { |environment| held.include?(environment) }

        raise GroupHeldElsewhereError,
          "`#{subject}`: `deps:` names `#{group}`, which exists only in #{held.map { |environment| "`#{environment}`" }.join(", ")} — " \
            "the target is placed in #{landing.map { |environment| "`#{environment}`" }.join(" or ")}: place it where the group is, " \
            "or declare the group's rows there (or outside every block) in dependencies.rb and `dev deps update`"
      end

      # The environments a target placed at +placement+ may land in.
      #
      # @param placement [Placement]
      # @param platform [Lifecycle::Platform, nil]
      # @return [Array<Deps::Environment>]
      sig { params(placement: Placement, platform: T.nilable(Lifecycle::Platform)).returns(T::Array[Deps::Environment]) }
      def environments_of(placement, platform)
        case placement
        when Placement::Image then [Deps::Environment::Image.new(name: placement.name)]
        when Placement::Host then host_environments(platform)
        else
          # simplecov:disable — the sealed placement has no third shape;
          # T.absurd keeps the static proof.
          T.absurd(placement)
          # simplecov:enable
        end
      end

      # The host environments a host-placed target may land in: the host
      # of the OS producing its platform natively, when dev hosts on that
      # OS (none for win64 — dev runs under WSL, a linux host); the host
      # of either OS for a platform-less target.
      #
      # @param platform [Lifecycle::Platform, nil]
      # @return [Array<Deps::Environment::Host>]
      sig { params(platform: T.nilable(Lifecycle::Platform)).returns(T::Array[Deps::Environment::Host]) }
      def host_environments(platform)
        oses = platform ? [platform.native_host_os.to_sym] : Deps::Environment::Host::OSES
        oses.select { |os| Deps::Environment::Host::OSES.include?(os) }.map { |os| Deps::Environment::Host.new(os:) }
      end
    end
  end
end
