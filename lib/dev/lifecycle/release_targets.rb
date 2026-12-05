# typed: strict
# frozen_string_literal: true

require_relative "target"
require_relative "target_pattern"
require_relative "target_declaration"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # What a release contains: the targets `release <version>` packages at
    # the tag and attaches to the GitHub release, from `release.targets` (a
    # list in the target grammar) or `release: {}` (every target of every
    # packageable declaration). A release target names its config when the
    # declaration has several, since a release holds one archive per
    # target and dev never picks between two values; a pattern spanning
    # two configs is refused at load with the config to name. A single
    # config needs no naming, and the platform axis may be left open.
    #
    # Owns the two other invariants of the list: every target is of a
    # packageable declaration, and no target appears twice.
    class ReleaseTargets
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A pattern that leaves the config open on a declaration naming
      # several, or — in the empty form — a packageable declaration that
      # names several.
      class ConfigNotNamedError < ArgumentError; end

      # A target of a declaration with `packager: none`: nothing to attach.
      class NotPackageableError < ArgumentError; end

      # A target listed twice.
      class DuplicateTargetError < ArgumentError; end

      # `release: {}` in a project with no packageable declaration.
      class NothingToReleaseError < ArgumentError; end

      # @return [Array<Target>] in declaration order
      sig { returns(T::Array[Target]) }
      attr_reader :targets

      # @param targets [Array<Target>] fully qualified, in declaration order
      # @raise [NotPackageableError]
      # @raise [DuplicateTargetError]
      sig { params(targets: T::Array[Target]).void }
      def initialize(targets:)
        @targets = T.let(targets.freeze, T::Array[Target])
        validate_packageable!
        validate_unique!
        freeze
      end

      class << self
        extend T::Sig

        # The targets `release.targets` names: each pattern with its config
        # given (when the declaration has several), spelled out per platform.
        #
        # @param patterns [Array<TargetPattern>] the list as parsed, in order
        # @return [ReleaseTargets]
        # @raise [ConfigNotNamedError]
        # @raise [NotPackageableError]
        # @raise [DuplicateTargetError]
        sig { params(patterns: T::Array[TargetPattern]).returns(ReleaseTargets) }
        def declared(patterns)
          patterns.each do |pattern|
            next unless pattern.declaration.configs.size > 1 && pattern.config.nil?

            raise ConfigNotNamedError,
              "release.targets: '#{pattern}' spans #{pattern.declaration.configs.map(&:serialize).join(" and ")} — a release " \
                "target names its config (#{pattern.declaration.configs.map { |config| "#{pattern}-#{config.serialize}" }.join(", ")})"
          end

          new(targets: patterns.flat_map(&:targets))
        end

        # The targets `release: {}` means: every target of every packageable
        # declaration — each of which must have at most one config, since
        # the empty form names none.
        #
        # @param targets [Array<TargetDeclaration>] the project's declarations
        # @return [ReleaseTargets]
        # @raise [NothingToReleaseError]
        # @raise [ConfigNotNamedError]
        sig { params(targets: T::Array[TargetDeclaration]).returns(ReleaseTargets) }
        def default(targets)
          packageable = targets.select(&:packageable?)
          if packageable.empty?
            raise NothingToReleaseError,
              "`release: {}` releases every packageable target, and no target is packageable " \
                "(every one declares `packager: none`) — declare a target to ship, or delete `release:`"
          end

          several = packageable.select { |declaration| declaration.configs.size > 1 }
          unless several.empty?
            raise ConfigNotNamedError,
              "`release: {}` releases every target of every packageable declaration, but " \
                "#{several.map { |declaration| "'#{declaration}'" }.join(", ")} #{several.one? ? "declares" : "declare"} several configs — " \
                "declare `release: { targets: [...] }` naming the config of each release target " \
                "(#{several.flat_map { |declaration| declaration.configs.map { |config| "#{declaration}-#{config.serialize}" } }.join(", ")})"
          end

          new(targets: packageable.flat_map(&:targets))
        end
      end

      # @return [Array<String>] the builds' names, in order
      sig { returns(T::Array[String]) }
      def names
        @targets.map(&:name)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@targets]
      end

      private

      # @return [void]
      # @raise [NotPackageableError]
      sig { void }
      def validate_packageable!
        unshipped = @targets.map(&:declaration).uniq.reject(&:packageable?)
        return if unshipped.empty?

        raise NotPackageableError,
          "release.targets names #{unshipped.map { |declaration| "'#{declaration}'" }.join(", ")}, which " \
            "#{unshipped.one? ? "declares" : "declare"} `packager: none` — it is built, never packaged, so a release " \
            "has nothing of it to attach; drop it from the release or give it a packager"
      end

      # @return [void]
      # @raise [DuplicateTargetError]
      sig { void }
      def validate_unique!
        duplicates = @targets.tally.select { |_target, count| count > 1 }.keys
        return if duplicates.empty?

        raise DuplicateTargetError,
          "release.targets names #{duplicates.map { |target| "'#{target}'" }.join(", ")} more than once"
      end
    end
  end
end
