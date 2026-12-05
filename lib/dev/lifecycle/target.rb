# typed: strict
# frozen_string_literal: true

require_relative "target_pattern"
require_relative "config"
require_relative "platform"
require_relative "target_declaration"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # One target: a declaration × one of its platforms × one of its
    # configs, with the fully-qualified name every verb, the store and the
    # archive carry — what `dev build`, `dev run` and `dev package` act on.
    # An axis the declaration does not declare is absent and contributes no
    # segment.
    #
    # Owns the invariant that each axis is present exactly when the
    # declaration declares it, and holds one of its declared values.
    class Target < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The platform is absent for a declaration that declares platforms,
      # present for one that does not, or outside its declared subset.
      class PlatformMismatchError < ArgumentError; end

      # The config is absent for a declaration that declares configs,
      # present for one that does not, or outside its declared subset.
      class ConfigMismatchError < ArgumentError; end

      const :declaration, TargetDeclaration
      const :platform, T.nilable(Platform), default: nil
      const :config, T.nilable(Config), default: nil

      # @param declaration [TargetDeclaration]
      # @param platform [Platform, nil] one of the declaration's, iff it declares any
      # @param config [Config, nil] one of the declaration's, iff it declares any
      # @raise [PlatformMismatchError]
      # @raise [ConfigMismatchError]
      sig { params(declaration: TargetDeclaration, platform: T.nilable(Platform), config: T.nilable(Config)).void }
      def initialize(declaration:, platform: nil, config: nil)
        super
        validate_platform!
        validate_config!
      end

      class << self
        extend T::Sig

        # The target a fully-qualified name spells, by the one grammar
        # (TargetPattern.parse): `<declaration>[-<platform>[-<config>]]`,
        # each segment present exactly when the declaration declares that
        # axis. What the store's directory names and a manifest's `build`
        # go through.
        #
        # @param name [String]
        # @param targets [Array<TargetDeclaration>] the project's declarations
        # @return [Target]
        # @raise [TargetPattern::UnknownTargetError]
        # @raise [TargetPattern::UnsupportedPlatformError]
        # @raise [TargetPattern::UnsupportedConfigError]
        # @raise [TargetPattern::TrailingSegmentError]
        # @raise [TargetPattern::PartialPatternError] when a declared axis is omitted
        sig { params(name: String, targets: T::Array[TargetDeclaration]).returns(Target) }
        def parse(name, targets)
          TargetPattern.parse(name, targets).target
        end
      end

      # The fully-qualified name: the declaration's, then the declared axes'.
      #
      # @return [String]
      sig { returns(String) }
      def name
        [declaration.name, platform&.serialize, config&.serialize].compact.join("-")
      end

      sig { returns(String) }
      def to_s
        name
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [declaration, platform, config]
      end

      private

      # @return [void]
      # @raise [PlatformMismatchError]
      sig { void }
      def validate_platform!
        given = platform
        if given.nil?
          return unless declaration.platforms?

          raise PlatformMismatchError,
            "target '#{declaration}' declares platforms (#{declaration.platforms.map(&:serialize).join(", ")}); a target of it names one"
        end
        return if declaration.platforms.include?(given)

        raise PlatformMismatchError, "target '#{declaration}' #{undeclared("platform", given, declaration.platforms)}"
      end

      # @return [void]
      # @raise [ConfigMismatchError]
      sig { void }
      def validate_config!
        given = config
        if given.nil?
          return unless declaration.configs?

          raise ConfigMismatchError,
            "target '#{declaration}' declares configs (#{declaration.configs.map(&:serialize).join(", ")}); a target of it names one"
        end
        return if declaration.configs.include?(given)

        raise ConfigMismatchError, "target '#{declaration}' #{undeclared("config", given, declaration.configs)}"
      end

      # @param axis [String] "platform" or "config"
      # @param value [Platform, Config] what was asked for
      # @param declared [Array<Platform>, Array<Config>] what the declaration has
      # @return [String] the clause after "target 'x' "
      sig { params(axis: String, value: T.any(Platform, Config), declared: T::Array[T.any(Platform, Config)]).returns(String) }
      def undeclared(axis, value, declared)
        return "declares no #{axis}s; its targets carry no #{axis} segment" if declared.empty?

        "does not declare #{axis} '#{value}' (declared: #{declared.map(&:serialize).join(", ")})"
      end
    end
  end
end
