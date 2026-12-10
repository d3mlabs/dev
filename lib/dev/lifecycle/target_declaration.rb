# typed: strict
# frozen_string_literal: true

require_relative "builder_spec"
require "dev/deps/scope"
require "dev/environment_ref"
require_relative "config"
require_relative "launcher_spec"
require_relative "packager_spec"
require_relative "platform"
require_relative "target_edges"
require_relative "../value_equality"
# Target and TargetDeclaration reference each other (a target names its
# declaration, a declaration enumerates its targets); target.rb requires
# this file, and `dev/lifecycle` loads both, so neither requires the other
# here.

module Dev
  module Lifecycle
    # One entry of dev.yml `targets:`: sugar for the targets it declares —
    # one per platform × config it names, each a Target with its own
    # fully-qualified name. Each declared axis contributes one segment to
    # the targets' names; a declaration naming neither is its own single
    # target.
    #
    # Also declares how its targets are made and used: a builder
    # (`builder:`; none for one whose stage is the checkout's tracked
    # files), a launcher (`run:`; none for one nothing executes), and a
    # packager (`packager:`; `archive` unless declared, `none` for one
    # that is built and never shipped). The ports are never per platform.
    #
    # And its edges (TargetEdges): where its targets run (`environment:`),
    # the lock groups they consume (`deps:`), the groups a consumer of
    # their artifact inherits (`exports:`), the targets their own
    # build on (`depends_on:`), and the targets whose exports their
    # shipment carries (`carries:`). The edges are one set shared by every
    # platform — the flat form, the five keys at the declaration level —
    # or one set per platform, when `platforms:` is a map of platform to
    # block holding the five keys; never both. The groups are names the
    # lock declares and the edges names in the target grammar; both are
    # resolved by Closure over the whole project, since an edge reaches
    # another declaration and a group lives in the lock. What is owned
    # here is each list's default and that nothing is named twice.
    #
    # Owns the rule that keeps the target grammar unambiguous: a
    # declaration's name may not end in a platform or config id.
    #
    # A plain value, not a T::Struct: the constructor takes the flat
    # form's five edge keywords as sugar over the per-platform edges it
    # stores, which a struct's generated constructor cannot.
    class TargetDeclaration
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

      # An edge key at the declaration level beside a `platforms:` map:
      # with the map, every edge lives inside each platform's block.
      class EdgeBesidePlatformsMapError < ArgumentError; end

      # The edges of a platform the declaration does not declare were asked for.
      class UndeclaredPlatformError < ArgumentError; end

      NAME_PATTERN = /\A[a-z0-9]+(-[a-z0-9]+)*\z/

      # What a declaration's lists hold: an axis id, a group's name, a
      # target's name — each with one spelling in a message.
      Id = T.type_alias { T.any(Platform, Config, Symbol, String) }

      # The `platforms:` key's two shapes: the list — the edges are the
      # declaration's five keys, shared — or the map of platform to its
      # own edges, the block form.
      PlatformsAxis = T.type_alias { T.any(T::Array[Platform], T::Hash[Platform, TargetEdges]) }

      # The dev.yml keys of the five edges, as a message spells them.
      EDGE_KEYS = T.let(["environment", "deps", "exports", "depends_on", "carries"].freeze, T::Array[String])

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
        # when the key is left out and by the dev.yml boundary when a
        # platform block leaves it out.
        #
        # @param builder [BuilderSpec, nil] the declaration's builder, if any
        # @return [Array<Symbol>] DEFAULT_BUILDER_DEPS with a builder, none without
        sig { params(builder: T.nilable(BuilderSpec)).returns(T::Array[Symbol]) }
        def default_deps(builder)
          builder ? DEFAULT_BUILDER_DEPS : []
        end
      end

      # @return [String] the `targets:` key
      sig { returns(String) }
      attr_reader :name

      # @return [String]
      sig { returns(String) }
      attr_reader :desc

      # @return [Array<Platform>] in declaration order: the first is the default `build` picks
      sig { returns(T::Array[Platform]) }
      attr_reader :platforms

      # @return [Array<Config>] in declaration order: the first is the default `build` picks
      sig { returns(T::Array[Config]) }
      attr_reader :configs

      # @return [BuilderSpec, nil] nil: no `builder:` — the checkout's tracked files are the stage
      sig { returns(T.nilable(BuilderSpec)) }
      attr_reader :builder

      # @return [LauncherSpec, nil] nil: no `run:` — nothing executes the declaration's targets
      sig { returns(T.nilable(LauncherSpec)) }
      attr_reader :launcher

      # @return [PackagerSpec] dev's `archive` unless declared
      sig { returns(PackagerSpec) }
      attr_reader :packager

      # @return [Hash{Platform, nil => TargetEdges}] the edges per declared
      #   platform, in declaration order: the flat form's one set under each
      #   platform, a `platforms:` map's own set per block; one entry under
      #   nil for a declaration with no platforms
      sig { returns(T::Hash[T.nilable(Platform), TargetEdges]) }
      attr_reader :edges

      # @param name [String] the `targets:` key
      # @param desc [String]
      # @param platforms [Array<Platform>, Hash{Platform => TargetEdges}] the declared
      #   subset, first = default — as a list with the edges shared (the five keywords
      #   below), or as a map of each platform to its own edges
      # @param configs [Array<Config>] the declared subset, first = default
      # @param builder [BuilderSpec, nil] how the stage is made; nil for the checkout's tracked files
      # @param launcher [LauncherSpec, nil] how a target is executed; nil when nothing executes it
      # @param packager [PackagerSpec] how the stage becomes the archive; dev's `archive` by default
      # @param environment [EnvironmentRef, nil] where every target runs; nil = the project's default
      # @param deps [Array<Symbol>, nil] the groups consumed; nil = the shape's default
      #   (DEFAULT_BUILDER_DEPS with a builder, none without) — the list replaces the default
      #   rather than adding to it, so `[]` opts out
      # @param exports [Array<Symbol>, nil] the groups exported; nil = DEFAULT_EXPORTS
      # @param depends_on [Array<String>, nil] the targets built on, as written; nil = none
      # @param carries [Array<String>, nil] the targets whose exports the
      #   shipment carries, as written; nil = none
      # @raise [InvalidTargetNameError]
      # @raise [ReservedTargetSuffixError]
      # @raise [DuplicateAxisValueError]
      # @raise [DuplicateEdgeError]
      # @raise [EdgeBesidePlatformsMapError] an edge keyword given with a `platforms` map
      sig do
        params(
          name: String,
          desc: String,
          platforms: PlatformsAxis,
          configs: T::Array[Config],
          builder: T.nilable(BuilderSpec),
          launcher: T.nilable(LauncherSpec),
          packager: PackagerSpec,
          environment: T.nilable(EnvironmentRef),
          deps: T.nilable(T::Array[Symbol]),
          exports: T.nilable(T::Array[Symbol]),
          depends_on: T.nilable(T::Array[String]),
          carries: T.nilable(T::Array[String]),
        ).void
      end
      def initialize(name:, desc: "(no description)", platforms: [], configs: [], builder: nil, launcher: nil,
                     packager: PackagerSpec::Archive.new, environment: nil, deps: nil, exports: nil, depends_on: nil, carries: nil)
        @name = name
        @desc = desc
        @platforms = T.let((platforms.is_a?(Hash) ? platforms.keys : platforms.dup).freeze, T::Array[Platform])
        @configs = T.let(configs.dup.freeze, T::Array[Config])
        @builder = builder
        @launcher = launcher
        @packager = packager
        shared = TargetEdges.new(
          environment:,
          deps: deps || TargetDeclaration.default_deps(builder),
          exports: exports || DEFAULT_EXPORTS,
          depends_on: depends_on || [],
          carries: carries || [],
        )
        given = { "environment" => environment, "deps" => deps, "exports" => exports, "depends_on" => depends_on, "carries" => carries }.compact.keys
        @edges = T.let(platform_edges(platforms, shared, given), T::Hash[T.nilable(Platform), TargetEdges])
        validate_name!
        validate_unique!("platforms", @platforms, DuplicateAxisValueError)
        validate_unique!("configs", @configs, DuplicateAxisValueError)
        validate_edges_unique!
      end

      # The edges of the targets on +platform+: the shared set, or the
      # platform's own block.
      #
      # @param platform [Platform, nil] a target's platform; nil for a
      #   platform-less declaration
      # @return [TargetEdges]
      # @raise [UndeclaredPlatformError]
      sig { params(platform: T.nilable(Platform)).returns(TargetEdges) }
      def edges_for(platform)
        edges.fetch(platform) do
          asked = platform.nil? ? "no platform" : "platform '#{platform}'"
          raise UndeclaredPlatformError,
            "target '#{name}' has no edges for #{asked}: " \
              "#{platforms? ? "its platforms are #{ids(platforms)}" : "it declares no platforms"}"
        end
      end

      # Whether every platform's targets have the same edges — the flat
      # form, or a map whose blocks agree — so a message about an edge
      # names the declaration alone rather than one platform's block.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def shared_edges?
        edges.values.uniq.one?
      end

      # The environment reference a target on +platform+ runs in, or nil
      # when the declaration leaves it to the project's default.
      #
      # @param platform [Platform, nil] a target's platform; nil for a
      #   platform-less declaration
      # @return [EnvironmentRef, nil]
      # @raise [UndeclaredPlatformError]
      sig { params(platform: T.nilable(Platform)).returns(T.nilable(EnvironmentRef)) }
      def environment_for(platform)
        edges_for(platform).environment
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
        [name, desc, platforms, configs, builder, launcher, packager, edges]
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

      # The edges per platform from the `platforms:` value: a list shares
      # +shared+ (the five keywords, settled) across its platforms, under
      # nil when empty; a map is its own blocks — and then the five
      # keywords must be left out, the either/or rule: with the map, every
      # edge lives inside each block and nowhere else.
      #
      # @param platforms [Array<Platform>, Hash{Platform => TargetEdges}]
      # @param shared [TargetEdges] the flat form's edges
      # @param given [Array<String>] the edge keywords the caller gave
      # @return [Hash{Platform, nil => TargetEdges}] frozen
      # @raise [EdgeBesidePlatformsMapError]
      sig { params(platforms: PlatformsAxis, shared: TargetEdges, given: T::Array[String]).returns(T::Hash[T.nilable(Platform), TargetEdges]) }
      def platform_edges(platforms, shared, given)
        return (platforms.empty? ? [nil] : platforms).to_h { |platform| [platform, shared] }.freeze unless platforms.is_a?(Hash)

        unless given.empty?
          raise EdgeBesidePlatformsMapError,
            "target '#{name}': #{given.map { |key| "`#{key}:`" }.join(", ")} beside a `platforms:` map — with the map, " \
              "every edge key (#{EDGE_KEYS.join(", ")}) lives inside each platform's block; move it there"
        end

        # A map with no block declares no platform, as an empty list does.
        platforms.empty? ? { nil => shared }.freeze : platforms.dup.freeze
      end

      # @param key [String] the list's dev.yml key, for the message
      # @param values [Array<Platform>, Array<Config>, Array<Symbol>, Array<String>]
      # @param error_class [Class] DuplicateAxisValueError for an axis, DuplicateEdgeError for an edge list
      # @param platform [Platform, nil] the block the list is in, for the message; nil when shared
      # @return [void]
      # @raise [DuplicateAxisValueError]
      # @raise [DuplicateEdgeError]
      sig { params(key: String, values: T::Array[Id], error_class: T.class_of(ArgumentError), platform: T.nilable(Platform)).void }
      def validate_unique!(key, values, error_class, platform: nil)
        duplicates = values.tally.select { |_value, count| count > 1 }.keys
        return if duplicates.empty?

        where = platform ? "#{platform}: " : ""
        raise error_class, "target '#{name}': #{where}#{key} lists #{ids(duplicates)} more than once"
      end

      # Nothing named twice in any edge list of any platform. One set
      # shared by every platform is reported unqualified; a map's blocks
      # each name theirs.
      #
      # @return [void]
      # @raise [DuplicateEdgeError]
      sig { void }
      def validate_edges_unique!
        edges.each do |platform, set|
          set.lists.each do |key, values|
            validate_unique!(key, values, DuplicateEdgeError, platform: shared_edges? ? nil : platform)
          end
        end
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
