# typed: strict
# frozen_string_literal: true

require_relative "config"
require_relative "platform"
require_relative "target_declaration"
require_relative "../value_equality"
# Target requires this file (Target.parse is the fully-qualified form of the
# grammar here); `dev/lifecycle` loads both.

module Dev
  module Lifecycle
    # The target grammar, `<declaration>[-<platform>[-<config>]]`, as one
    # parser for every surface that spells a target: the CLI argument,
    # `deploy.<channel>.targets`, `release.targets`, the store's directory
    # names. Fully qualified it names one target; partially qualified it
    # is a pattern over the declaration's axes, an omitted segment meaning
    # "any".
    #
    # Longest declaration-name prefix first, then an optional platform id,
    # then an optional config id.
    class TargetPattern < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The name starts with no declaration's name.
      class UnknownTargetError < ArgumentError; end

      # A platform segment the declaration does not declare (or no
      # platform at all, for a declaration that declares none).
      class UnsupportedPlatformError < ArgumentError; end

      # A config segment the declaration does not declare.
      class UnsupportedConfigError < ArgumentError; end

      # Something after the platform and config segments.
      class TrailingSegmentError < ArgumentError; end

      # A single target was asked of a pattern that omits a declared axis.
      class PartialPatternError < ArgumentError; end

      const :declaration, TargetDeclaration
      const :platform, T.nilable(Platform), default: nil
      const :config, T.nilable(Config), default: nil

      class << self
        extend T::Sig

        # @param name [String] a target name or pattern as written
        # @param targets [Array<TargetDeclaration>] the project's declarations
        # @return [TargetPattern]
        # @raise [UnknownTargetError]
        # @raise [UnsupportedPlatformError]
        # @raise [UnsupportedConfigError]
        # @raise [TrailingSegmentError]
        sig { params(name: String, targets: T::Array[TargetDeclaration]).returns(TargetPattern) }
        def parse(name, targets)
          declaration = longest_prefix(name, targets)
          segments = name.delete_prefix(declaration.name).delete_prefix("-").split("-")
          platform = take_platform(segments, declaration)
          config = take_config(segments, declaration)
          unless segments.empty?
            raise TrailingSegmentError,
              "'#{name}': '#{segments.join("-")}' follows the target's segments (#{grammar(declaration)})"
          end

          new(declaration:, platform:, config:)
        end

        private

        # @param name [String]
        # @param targets [Array<TargetDeclaration>]
        # @return [TargetDeclaration] the declaration whose name is the longest
        #   prefix of `name` on a segment boundary
        # @raise [UnknownTargetError]
        sig { params(name: String, targets: T::Array[TargetDeclaration]).returns(TargetDeclaration) }
        def longest_prefix(name, targets)
          candidates = targets.select { |declaration| name == declaration.name || name.start_with?("#{declaration.name}-") }
          candidates.max_by { |declaration| declaration.name.length } || raise(UnknownTargetError,
            "'#{name}' names no declared target (targets: #{targets.map(&:name).join(", ")})")
        end

        # Consume the platform segment when the next one is a platform id.
        #
        # @param segments [Array<String>] mutated: the id is shifted off
        # @param declaration [TargetDeclaration]
        # @return [Platform, nil]
        # @raise [UnsupportedPlatformError]
        sig { params(segments: T::Array[String], declaration: TargetDeclaration).returns(T.nilable(Platform)) }
        def take_platform(segments, declaration)
          word = segments.first
          return nil unless word && Platform.id?(word)

          platform = Platform.parse(T.must(segments.shift))
          return platform if declaration.platforms.include?(platform)

          raise UnsupportedPlatformError, "target '#{declaration}' #{undeclared("platform", platform, declaration.platforms)}"
        end

        # Consume the config segment when the next one is a config id.
        #
        # @param segments [Array<String>] mutated: the id is shifted off
        # @param declaration [TargetDeclaration]
        # @return [Config, nil]
        # @raise [UnsupportedConfigError]
        sig { params(segments: T::Array[String], declaration: TargetDeclaration).returns(T.nilable(Config)) }
        def take_config(segments, declaration)
          word = segments.first
          return nil unless word && Config.id?(word)

          config = Config.parse(T.must(segments.shift))
          return config if declaration.configs.include?(config)

          raise UnsupportedConfigError, "target '#{declaration}' #{undeclared("config", config, declaration.configs)}"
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

        # @param declaration [TargetDeclaration]
        # @return [String] the shape of this declaration's target names
        sig { params(declaration: TargetDeclaration).returns(String) }
        def grammar(declaration)
          shape = [declaration.name]
          shape << "<#{declaration.platforms.map(&:serialize).join("|")}>" if declaration.platforms?
          shape << "<#{declaration.configs.map(&:serialize).join("|")}>" if declaration.configs?
          "the grammar is #{shape.join("-")}"
        end
      end

      # Whether every axis the declaration declares is given — the pattern
      # names exactly one target.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def fully_qualified?
        (!declaration.platforms? || !platform.nil?) && (!declaration.configs? || !config.nil?)
      end

      # The one target a fully-qualified pattern names.
      #
      # @return [Target]
      # @raise [PartialPatternError]
      sig { returns(Target) }
      def target
        unless fully_qualified?
          spanned = targets
          raise PartialPatternError,
            "'#{name}' omits a declared axis: it is a pattern over #{spanned.size} " \
              "#{spanned.one? ? "target" : "targets"} (#{spanned.map(&:name).join(", ")}) — name one fully"
        end

        Target.new(declaration:, platform:, config:)
      end

      # The pattern with the platform segment it omits supplied by
      # +platform+ — what a bare name means read from a target on that
      # platform: `depends_on: [app]` from a win64 target is `app-win64`.
      # Unchanged when the pattern spells its platform (a qualified name
      # means that target), when the declaration declares none, or when
      # +platform+ is not among the declaration's — then the pattern
      # still omits the axis, and #target refuses it as before.
      #
      # @param platform [Platform, nil] the reading target's platform; nil
      #   for a platform-less one, which supplies nothing
      # @return [TargetPattern]
      sig { params(platform: T.nilable(Platform)).returns(TargetPattern) }
      def on_platform(platform)
        return self unless self.platform.nil? && platform && declaration.platforms.include?(platform)

        TargetPattern.new(declaration:, platform:, config:)
      end

      # Every target of the declaration the pattern admits, in the
      # declaration's axis order.
      #
      # @return [Array<Target>]
      sig { returns(T::Array[Target]) }
      def targets
        declaration.targets.select { |candidate| matches?(candidate) }
      end

      # Whether a target is one of this pattern's.
      #
      # @param candidate [Target]
      # @return [Boolean]
      sig { params(candidate: Target).returns(T::Boolean) }
      def matches?(candidate)
        candidate.declaration == declaration && (platform.nil? || candidate.platform == platform) &&
          (config.nil? || candidate.config == config)
      end

      # The pattern as written: the declaration's name, then the given axes.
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
    end
  end
end
