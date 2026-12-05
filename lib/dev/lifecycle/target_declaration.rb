# typed: strict
# frozen_string_literal: true

require_relative "builder_spec"
require "dev/deps/scope"
require "dev/environment_ref"
require_relative "config"
require_relative "launcher_spec"
require_relative "packager_spec"
require_relative "platform"
require_relative "target_environment"
require_relative "../value_equality"
# Target and TargetDeclaration reference each other (a target names its
# declaration, a declaration enumerates its targets); target.rb requires
# this file, and `dev/lifecycle` loads both, so neither requires the other
# here.

module Dev
  module Lifecycle
    # One entry of dev.yml `targets:`: sugar for the targets it declares —
    # one per platform × config it names, each a Target with its own
    # fully-qualified name — and the environment they run in. Each
    # declared axis contributes one segment to the targets' names; a
    # declaration naming neither is its own single target.
    #
    # Also declares how its targets are made and used: a builder
    # (`builder:`; none for one whose stage is the checkout's tracked
    # files), a launcher (`run:`; none for one nothing executes), and a
    # packager (`packager:`; `archive` unless declared, `none` for one
    # that is built and never shipped).
    #
    # And its edges, shared by its targets as the ports are: the lock
    # groups its targets consume (`deps:`), the groups a consumer of its
    # artifact inherits (`exports:`), and the targets its own build on
    # (`depends_on:`). The groups are names the lock declares and the
    # edges names in the target grammar; both are resolved by Closure over
    # the whole project, since an edge reaches another declaration and a
    # group lives in the lock. What is owned here is each list's default
    # and that nothing is named twice.
    #
    # Owns the rule that keeps the target grammar unambiguous: a
    # declaration's name may not end in a platform or config id. Owns the
    # fit between its environment and its platforms: a per-platform
    # environment names exactly the platforms declared.
    class TargetDeclaration < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The name is not a `-`-joined sequence of lower-case alphanumeric
      # segments — the shape a target name, a store directory and an
      # archive file can all carry unchanged.
      class InvalidTargetNameError < ArgumentError; end

      # The name's last segment is a platform or config id — a target of a
      # shorter declaration would be spelled the same way.
      class ReservedTargetSuffixError < ArgumentError; end

      # A platform or config declared twice on one declaration.
      class DuplicateAxisValueError < ArgumentError; end

      # A group named twice in `deps:` or `exports:`, or a target twice in
      # `depends_on:`.
      class DuplicateEdgeError < ArgumentError; end

      # A per-platform `environment:` whose platforms are not exactly the
      # declaration's — one it does not declare, one it declares left out,
      # or any at all on a declaration with no `platforms:`.
      class EnvironmentPlatformsError < ArgumentError; end

      NAME_PATTERN = /\A[a-z0-9]+(-[a-z0-9]+)*\z/

      # What a declaration's lists hold: an axis id, a group's name, a
      # target's name — each with one spelling in a message.
      Id = T.type_alias { T.any(Platform, Config, Symbol, String) }

      # What a declaration with a `builder:` consumes when it names no
      # `deps:`: the toolchain and the project's own pins — what every
      # buildable target shared before an edge could say otherwise. One
      # without a builder consumes nothing by default: a check over the
      # sources names what it needs.
      DEFAULT_BUILDER_DEPS = T.let([Deps::Scope::BUILD_GROUP, Deps::Scope::ROOT_GROUP].freeze, T::Array[Symbol])
      # What a declaration exports when it names no `exports:`: the root
      # group, this repo's ungrouped declarations — what a consumer of its
      # artifact inherited before the key existed.
      DEFAULT_EXPORTS = T.let([Deps::Scope::ROOT_GROUP].freeze, T::Array[Symbol])

      class << self
        extend T::Sig

        # The `deps` a declaration of this shape consumes when it names
        # none — the one spelling of the default, read by the constructor
        # when the key is left out and by the dev.yml boundary when it is
        # absent there.
        #
        # @param builder [BuilderSpec, nil] the declaration's builder, if any
        # @return [Array<Symbol>] DEFAULT_BUILDER_DEPS with a builder, none without
        sig { params(builder: T.nilable(BuilderSpec)).returns(T::Array[Symbol]) }
        def default_deps(builder)
          builder ? DEFAULT_BUILDER_DEPS : []
        end
      end

      const :name, String
      const :desc, String, default: "(no description)"
      # In declaration order: the first is the default `build` picks.
      const :platforms, T::Array[Platform], default: []
      const :configs, T::Array[Config], default: []
      # nil: no `builder:` — the checkout's tracked files are the stage.
      const :builder, T.nilable(BuilderSpec), default: nil
      # nil: no `run:` — nothing executes the declaration's targets.
      const :launcher, T.nilable(LauncherSpec), default: nil
      const :packager, PackagerSpec, factory: -> { PackagerSpec::Archive.new }
      # Where the targets run, as declared; nil leaves it to the project's
      # default, as a command's absent `environment:` does.
      const :environment, T.nilable(TargetEnvironment), default: nil
      # The lock groups the targets consume — what a verb installs before
      # acting on one; as declared, or the shape's default
      # (DEFAULT_BUILDER_DEPS with a builder, none without). Replaces the
      # default rather than adding to it, so `deps: []` opts out. The
      # constructor settles the value from the shape; the prop's own
      # default is never reached.
      const :deps, T::Array[Symbol], default: []
      # The lock groups a consumer of the targets' artifact inherits, and
      # what a dependent target reaches along its `depends_on:` edge; as
      # declared, or DEFAULT_EXPORTS.
      const :exports, T::Array[Symbol], default: DEFAULT_EXPORTS
      # The targets these build on, as written: names in the target
      # grammar, each admitting one target — resolved by Closure, since a
      # name reaches another declaration.
      const :depends_on, T::Array[String], default: []

      # @param name [String] the `targets:` key
      # @param desc [String]
      # @param platforms [Array<Platform>] the declared subset, first = default
      # @param configs [Array<Config>] the declared subset, first = default
      # @param builder [BuilderSpec, nil] how the stage is made; nil for the checkout's tracked files
      # @param launcher [LauncherSpec, nil] how a target is executed; nil when nothing executes it
      # @param packager [PackagerSpec] how the stage becomes the archive; dev's `archive` by default
      # @param environment [TargetEnvironment, nil] where the targets run; nil = the project's default
      # @param deps [Array<Symbol>] the groups consumed; left out, the shape's default
      # @param exports [Array<Symbol>] the groups exported; left out, DEFAULT_EXPORTS
      # @param depends_on [Array<String>] the targets built on, as written
      # @raise [InvalidTargetNameError]
      # @raise [ReservedTargetSuffixError]
      # @raise [DuplicateAxisValueError]
      # @raise [DuplicateEdgeError]
      # @raise [EnvironmentPlatformsError]
      # `deps` defaults by the shape — Ruby evaluates a keyword's default
      # after the keywords before it, so `builder` is settled here — and a
      # caller that leaves the key out gets that default, not nil.
      sig do
        params(
          name: String,
          desc: String,
          platforms: T::Array[Platform],
          configs: T::Array[Config],
          builder: T.nilable(BuilderSpec),
          launcher: T.nilable(LauncherSpec),
          packager: PackagerSpec,
          environment: T.nilable(TargetEnvironment),
          deps: T::Array[Symbol],
          exports: T::Array[Symbol],
          depends_on: T::Array[String],
        ).void
      end
      def initialize(name:, desc: "(no description)", platforms: [], configs: [], builder: nil, launcher: nil,
                     packager: PackagerSpec::Archive.new, environment: nil, deps: TargetDeclaration.default_deps(builder),
                     exports: DEFAULT_EXPORTS, depends_on: [])
        super
        validate_name!
        validate_unique!("platforms", platforms, DuplicateAxisValueError)
        validate_unique!("configs", configs, DuplicateAxisValueError)
        validate_unique!("deps", deps, DuplicateEdgeError)
        validate_unique!("exports", exports, DuplicateEdgeError)
        validate_unique!("depends_on", depends_on, DuplicateEdgeError)
        validate_environment_platforms!
      end

      # The environment reference a target on +platform+ runs in: the one
      # declared for every target, the one declared for that platform, or
      # nil when the declaration leaves it to the project's default.
      #
      # @param platform [Platform, nil] a target's platform; nil for a
      #   platform-less declaration, whose environment is never per platform
      # @return [EnvironmentRef, nil]
      sig { params(platform: T.nilable(Platform)).returns(T.nilable(EnvironmentRef)) }
      def environment_for(platform)
        declared = environment
        case declared
        when nil then nil
        when TargetEnvironment::Single then declared.reference
        when TargetEnvironment::PerPlatform
          # A platform-less declaration never carries a per-platform environment
          # (validate_environment_platforms!), and a declared platform is
          # always a key of it.
          declared.references.fetch(T.must(platform))
        else
          # simplecov:disable — the sealed declaration has no third shape;
          # T.absurd keeps the static proof.
          T.absurd(declared)
          # simplecov:enable
        end
      end

      # Whether the declaration has a `builder:`; one that does not is
      # still built, its stage being the checkout's tracked files.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def buildable?
        !builder.nil?
      end

      # Whether the declaration has a `run:`; one that does not has nothing
      # to execute, and `dev run` refuses it by name.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def runnable?
        !launcher.nil?
      end

      # Whether the declaration's targets are ever shipped: every packager
      # but `none`. One that is not is invisible to `package`, `release`
      # and `deploy`.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def packageable?
        !packager.is_a?(PackagerSpec::None)
      end

      # Whether this declaration's targets carry a platform segment.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def platforms?
        !platforms.empty?
      end

      # Whether this declaration's targets carry a config segment.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def configs?
        !configs.empty?
      end

      # Every target of this declaration: the cross product of its declared
      # axes in declaration order (one target for a declaration naming none).
      #
      # @return [Array<Target>]
      sig { returns(T::Array[Target]) }
      def targets
        platform_axis = platforms? ? platforms : [nil]
        config_axis = configs? ? configs : [nil]
        platform_axis.product(config_axis).map { |platform, config| Target.new(declaration: self, platform:, config:) }
      end


      # Every name that, parsed against this declaration, names a target or
      # a pattern over its targets: the bare name, each axis alone, and the
      # fully-qualified targets. What a command may not be named like.
      #
      # @return [Array<String>]
      sig { returns(T::Array[String]) }
      def pattern_names
        platform_axis = [nil] + platforms
        config_axis = [nil] + configs
        platform_axis.product(config_axis).map { |platform, config| [name, platform&.serialize, config&.serialize].compact.join("-") }
      end

      sig { returns(String) }
      def to_s
        name
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [name, desc, platforms, configs, builder, launcher, packager, environment, deps, exports, depends_on]
      end

      private

      # @return [void]
      # @raise [InvalidTargetNameError]
      # @raise [ReservedTargetSuffixError]
      sig { void }
      def validate_name!
        unless NAME_PATTERN.match?(name)
          raise InvalidTargetNameError,
            "target #{name.inspect}: a target name is lower-case alphanumeric segments joined by single dashes"
        end

        segments = name.split("-")
        last = T.must(segments.last)
        return if segments.one? || !(Platform.id?(last) || Config.id?(last))

        raise ReservedTargetSuffixError,
          "target '#{name}' ends in the platform or config id '#{last}', which would spell a target of " \
            "'#{segments[0...-1]&.join("-")}' — rename the target"
      end

      # @param key [String] the list's dev.yml key, for the message
      # @param values [Array<Platform>, Array<Config>, Array<Symbol>, Array<String>]
      # @param error_class [Class] DuplicateAxisValueError for an axis, DuplicateEdgeError for an edge list
      # @return [void]
      # @raise [DuplicateAxisValueError]
      # @raise [DuplicateEdgeError]
      sig { params(key: String, values: T::Array[Id], error_class: T.class_of(ArgumentError)).void }
      def validate_unique!(key, values, error_class)
        duplicates = values.tally.select { |_value, count| count > 1 }.keys
        return if duplicates.empty?

        raise error_class, "target '#{name}': #{key} lists #{ids(duplicates)} more than once"
      end

      # A per-platform environment must name the declared platforms, all of
      # them and no other: a target on an unnamed platform would have no
      # environment, and a named platform the declaration lacks is a typo or a
      # stale line — dev never guesses which.
      #
      # @return [void]
      # @raise [EnvironmentPlatformsError]
      sig { void }
      def validate_environment_platforms!
        declared = environment
        return unless declared.is_a?(TargetEnvironment::PerPlatform)

        unless platforms?
          raise EnvironmentPlatformsError,
            "target '#{name}' declares no platforms, so `environment:` takes one value, not one per platform " \
              "(got #{declared})"
        end

        undeclared = declared.platforms - platforms
        missing = platforms - declared.platforms
        return if undeclared.empty? && missing.empty?

        faults = []
        faults << "names #{ids(undeclared)}, which the target does not declare" unless undeclared.empty?
        faults << "leaves out #{ids(missing)}" unless missing.empty?
        raise EnvironmentPlatformsError,
          "target '#{name}': the per-platform `environment:` #{faults.join(" and ")} — name exactly its platforms " \
            "(#{ids(platforms)})"
      end

      # @param values [Array<Platform>, Array<Config>, Array<Symbol>, Array<String>] ids, as each
      #   spells itself (an enum's serialized value, a group's or target's name)
      # @return [String] the ids, comma-separated
      sig { params(values: T::Array[Id]).returns(String) }
      def ids(values)
        values.map { |value| value.is_a?(T::Enum) ? value.serialize : value.to_s }.join(", ")
      end
    end
  end
end
