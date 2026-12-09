# typed: strict
# frozen_string_literal: true

require "dev/environment_ref"
require "dev/lifecycle"

module Dev
  module Cli
    # Parses the dev.yml `targets:` mapping into Lifecycle::TargetDeclaration values —
    # the dev.yml boundary for the lifecycle vocabulary, as CommandParser is
    # for commands. Each entry's `desc`, `platforms`,
    # `configs` and `environment` are coerced here; the ids go through the
    # enums' parse, so an id outside dev's closed sets fails at load with
    # the set listed, and `environment` becomes references the composition
    # root binds against the lock (the parser stays lock-free, as
    # CommandParser does). One key per port — `builder:`, `run:` and
    # `packager:` — and the value says how: a string is a
    # script (a command line run at the project root), a built-in's name or
    # a one-key mapping of that name to its options is the built-in. dev has
    # no built-in builder or launcher; its packagers are `archive` (the default,
    # `{ archive: { format: tar, split: 2GiB, files: [bin, lib], vendor:
    # true } }` with options), `as-is` and `none`. The rules a single target
    # owns (its name's shape and suffix, duplicate axis values, an edge key
    # beside a `platforms:` map) are TargetDeclaration's and surface from
    # its constructor; the rules that span targets and commands are
    # ProjectManifestLoader's.
    #
    # The edges — `environment:` as a name, `deps:` and `exports:` as lists
    # of group names, `depends_on:` as a list of target names — are read as
    # declared and left unresolved: a group is the lock's to admit and a
    # target name resolves only over every declaration, so both are
    # Lifecycle::Closure's, built by the composition root. They live at the
    # declaration level when `platforms:` is absent or a list, shared by
    # every platform, or inside each block when `platforms:` is a map of
    # platform id to the four keys (Lifecycle::TargetEdges). Absent, the
    # declaration's defaults apply wherever the keys live
    # (TargetDeclaration.default_deps, DEFAULT_EXPORTS): the declaration
    # fills the flat form's, this parser a block's; declared empty they
    # are empty.
    #
    # `environment:` as a mapping of platform id → name is the retired
    # spelling of the block form, read for one release: it becomes one
    # block per platform carrying the declaration's other three keys, and
    # #deprecations names the move. Delete with the cleanup release.
    #
    # Stateless: reusable across manifests, inputs arrive as method arguments.
    class TargetDeclarationParser
      extend T::Sig

      # `targets:` holding something other than a mapping of name → entry.
      class InvalidTargetsError < ArgumentError; end

      # A target entry that is not a mapping (a bare string, a list).
      class InvalidTargetError < ArgumentError; end

      # `platforms:` or `configs:` not a list of ids, or an id outside the set.
      class InvalidAxisError < ArgumentError; end

      # A `platforms:` map whose block is not a mapping of the four edge
      # keys — a bare value, or a key that is the declaration's.
      class InvalidPlatformBlockError < ArgumentError; end

      # `environment:` that is neither a name nor, in the retired spelling,
      # a mapping of platform id → name; a mapping whose key is no platform
      # id, whose value is no name, or whose platforms are not exactly the
      # declaration's.
      class InvalidEnvironmentError < ArgumentError; end

      # `builder:` that is not a script's non-empty command line — a
      # mapping included, since dev has no built-in builder to name yet.
      class InvalidBuilderError < ArgumentError; end

      # `run:` that is not a command's non-empty line — a mapping included,
      # since dev has no built-in launcher to name.
      class InvalidRunError < ArgumentError; end

      # `packager:` that is neither a script's non-empty command line nor a
      # built-in: a mapping naming no built-in, or carrying options that
      # are not the built-in's.
      class InvalidPackagerError < ArgumentError; end

      # `deps:` or `exports:` that is not a list of group names.
      class InvalidGroupsError < ArgumentError; end

      # `depends_on:` that is not a list of target names.
      class InvalidDependsOnError < ArgumentError; end

      PLATFORMS_KEY = "platforms"
      CONFIGS_KEY = "configs"
      ENVIRONMENT_KEY = "environment"
      DEPS_KEY = "deps"
      EXPORTS_KEY = "exports"
      DEPENDS_ON_KEY = "depends_on"
      BUILDER_KEY = "builder"
      RUN_KEY = "run"
      PACKAGER_KEY = "packager"
      ARCHIVE_NAME = "archive"
      AS_IS_NAME = "as-is"
      AS_IS_KIND_KEY = "kind"
      NONE_NAME = "none"
      RUBYGEM_NAME = "rubygem"
      RUBYGEM_GEMSPEC_KEY = "gemspec"
      ARCHIVE_FORMAT_KEY = "format"
      ARCHIVE_SPLIT_KEY = "split"
      ARCHIVE_VENDOR_KEY = "vendor"
      ARCHIVE_FILES_KEY = "files"
      ARCHIVE_OPTION_KEYS = T.let(
        [ARCHIVE_FORMAT_KEY, ARCHIVE_SPLIT_KEY, ARCHIVE_VENDOR_KEY, ARCHIVE_FILES_KEY].freeze,
        T::Array[String],
      )
      # What a `platforms:` block holds: the four edge keys and nothing else.
      BLOCK_KEYS = T.let([ENVIRONMENT_KEY, DEPS_KEY, EXPORTS_KEY, DEPENDS_ON_KEY].freeze, T::Array[String])

      TargetHash = T.type_alias { T::Hash[String, T.untyped] }
      PlatformBlocks = T.type_alias { T::Hash[Lifecycle::Platform, Lifecycle::TargetEdges] }

      # The four edge keys at the declaration level, as read: nil where
      # the key is absent, for the declaration to fill with its default —
      # or to refuse beside a `platforms:` map, where a value means the
      # key was spelled.
      class FlatEdges < T::Struct
        const :environment, T.nilable(EnvironmentRef), default: nil
        const :deps, T.nilable(T::Array[Symbol]), default: nil
        const :exports, T.nilable(T::Array[Symbol]), default: nil
        const :depends_on, T.nilable(T::Array[String]), default: nil
      end

      # Parse the whole `targets:` mapping; absent means none declared.
      #
      # @param raw [Object] the `targets` value as YAML delivered it
      # @return [Hash{String => Lifecycle::TargetDeclaration}] in declaration order
      # @raise [InvalidTargetsError]
      # @raise [InvalidTargetError]
      # @raise [InvalidAxisError]
      # @raise [InvalidPlatformBlockError]
      # @raise [InvalidBuilderError]
      # @raise [InvalidRunError]
      # @raise [InvalidPackagerError]
      # @raise [InvalidEnvironmentError]
      # @raise [InvalidGroupsError]
      # @raise [InvalidDependsOnError]
      # @raise [Lifecycle::TargetDeclaration::InvalidTargetNameError]
      # @raise [Lifecycle::TargetDeclaration::ReservedTargetSuffixError]
      # @raise [Lifecycle::TargetDeclaration::DuplicateAxisValueError]
      # @raise [Lifecycle::TargetDeclaration::DuplicateEdgeError]
      # @raise [Lifecycle::TargetDeclaration::EdgeBesidePlatformsMapError]
      sig { params(raw: T.untyped).returns(T::Hash[String, Lifecycle::TargetDeclaration]) }
      def parse_all(raw)
        return {} if raw.nil?
        raise InvalidTargetsError, "'targets' must be a mapping of name to target" unless raw.is_a?(Hash)

        raw.to_h do |name, entry|
          name = name.to_s
          unless entry.is_a?(Hash)
            raise InvalidTargetError,
              "target '#{name}': expected a mapping " \
                "(desc, platforms, configs, environment, builder, run, packager, deps, exports, depends_on)"
          end

          [name, parse(name, entry)]
        end
      end

      # Parse one target entry.
      #
      # @param name [String] the `targets:` key
      # @param target_hash [TargetHash] the entry
      # @return [Lifecycle::TargetDeclaration]
      # @raise [InvalidAxisError]
      # @raise [InvalidPlatformBlockError]
      # @raise [InvalidBuilderError]
      # @raise [InvalidRunError]
      # @raise [InvalidPackagerError]
      # @raise [InvalidEnvironmentError]
      # @raise [InvalidGroupsError]
      # @raise [InvalidDependsOnError]
      # @raise [Lifecycle::TargetDeclaration::InvalidTargetNameError]
      # @raise [Lifecycle::TargetDeclaration::ReservedTargetSuffixError]
      # @raise [Lifecycle::TargetDeclaration::DuplicateAxisValueError]
      # @raise [Lifecycle::TargetDeclaration::DuplicateEdgeError]
      # @raise [Lifecycle::TargetDeclaration::EdgeBesidePlatformsMapError]
      sig { params(name: String, target_hash: TargetHash).returns(Lifecycle::TargetDeclaration) }
      def parse(name, target_hash)
        # Coerces NilClass, TrueClass and FalseClass to String, as CommandParser does.
        desc = target_hash["desc"].to_s
        builder = parse_builder(name, target_hash)
        # In the retired spelling the declaration's four keys became the
        # blocks, so none is left at the declaration level. Otherwise as
        # read — absent is nil, and the declaration fills its own
        # defaults, or refuses a key beside a `platforms:` map.
        flat = retired_environment_map?(target_hash) ? FlatEdges.new : parse_flat_edges(name, target_hash)
        Lifecycle::TargetDeclaration.new(
          name:,
          desc: desc.empty? ? "(no description)" : desc,
          platforms: parse_platforms(name, target_hash, builder),
          configs: axis_ids(name, CONFIGS_KEY, target_hash[CONFIGS_KEY]).map { |id| parse_config(name, id) },
          builder:,
          launcher: parse_launcher(name, target_hash),
          packager: parse_packager(name, target_hash),
          environment: flat.environment,
          deps: flat.deps,
          exports: flat.exports,
          depends_on: flat.depends_on,
        )
      end

      # One `deprecated:` line per target still spelling `environment:` as
      # a mapping of platform id → name, naming the block form it became.
      # Read on the raw entries, so the note stands whether or not the
      # block parses on this dev.
      #
      # @param raw [Object] the `targets` value as YAML delivered it
      # @return [Array<String>] in declaration order; empty when none does
      sig { params(raw: T.untyped).returns(T::Array[String]) }
      def deprecations(raw)
        return [] unless raw.is_a?(Hash)

        raw.filter_map do |name, entry|
          next unless entry.is_a?(Hash) && retired_environment_map?(entry)

          blocks = entry[ENVIRONMENT_KEY].map { |platform, value| "#{platform}: { #{ENVIRONMENT_KEY}: #{value}, … }" }
          "deprecated: target '#{name}' spells `#{ENVIRONMENT_KEY}:` as a map of platform to name, which is retired — " \
            "a platform's edges live in its `#{PLATFORMS_KEY}:` block: `#{PLATFORMS_KEY}: { #{blocks.join(", ")} }`, " \
            "each block holding its #{DEPS_KEY}, #{EXPORTS_KEY} and #{DEPENDS_ON_KEY}; the map is read until the cleanup release"
        end
      end

      private

      # The `platforms:` key in either shape: a list of ids, the edges
      # being the declaration's (or, in the retired spelling, one block
      # per id carrying the `environment:` map's entry beside the
      # declaration's other three keys); or a map of id → block.
      #
      # @param name [String] the target, for messages
      # @param target_hash [TargetHash]
      # @param builder [Lifecycle::BuilderSpec, nil] what a block's absent `deps:` defaults by
      # @return [Array<Lifecycle::Platform>, PlatformBlocks]
      # @raise [InvalidAxisError]
      # @raise [InvalidPlatformBlockError]
      # @raise [InvalidEnvironmentError]
      # @raise [InvalidGroupsError]
      # @raise [InvalidDependsOnError]
      sig do
        params(name: String, target_hash: TargetHash, builder: T.nilable(Lifecycle::BuilderSpec))
          .returns(T.any(T::Array[Lifecycle::Platform], PlatformBlocks))
      end
      def parse_platforms(name, target_hash, builder)
        raw = target_hash[PLATFORMS_KEY]
        return parse_platform_blocks(name, raw, builder) if raw.is_a?(Hash)

        platforms = axis_ids(name, PLATFORMS_KEY, raw).map { |id| parse_platform(name, id) }
        return platforms unless retired_environment_map?(target_hash)

        environment_map_blocks(name, platforms, target_hash, builder)
      end

      # The map form: each platform id to the block of its edges, a
      # block's absent keys filled with the declaration's defaults.
      #
      # @param name [String] the target, for messages
      # @param raw [Hash] the `platforms:` mapping
      # @param builder [Lifecycle::BuilderSpec, nil] what a block's absent `deps:` defaults by
      # @return [PlatformBlocks] in declaration order
      # @raise [InvalidAxisError] a key that is no platform id
      # @raise [InvalidPlatformBlockError]
      # @raise [InvalidEnvironmentError]
      # @raise [InvalidGroupsError]
      # @raise [InvalidDependsOnError]
      sig { params(name: String, raw: T::Hash[T.untyped, T.untyped], builder: T.nilable(Lifecycle::BuilderSpec)).returns(PlatformBlocks) }
      def parse_platform_blocks(name, raw, builder)
        raw.to_h do |id, block|
          platform = parse_platform(name, id.to_s)
          where = "`#{PLATFORMS_KEY}: #{id}:` "
          unless block.is_a?(Hash)
            raise InvalidPlatformBlockError,
              "target '#{name}': #{where}is a mapping of the platform's edges " \
                "(`{ #{ENVIRONMENT_KEY}: <name>, #{DEPS_KEY}: [build, project] }`; `{}` for the defaults), got #{block.inspect}"
          end

          unknown = block.keys.map(&:to_s) - BLOCK_KEYS
          unless unknown.empty?
            raise InvalidPlatformBlockError,
              "target '#{name}': #{where}takes #{BLOCK_KEYS.join(", ")}, not #{unknown.join(", ")} — " \
                "desc, #{BUILDER_KEY}, #{RUN_KEY}, #{PACKAGER_KEY} and #{CONFIGS_KEY} are the declaration's, never one platform's"
          end

          [platform, parse_block_edges(name, block, builder, where:)]
        end
      end

      # The retired spelling: `platforms:` as a list beside `environment:`
      # as a map — one block per platform, the map's entry for it beside
      # the declaration's `deps:`, `exports:` and `depends_on:`. The map
      # must name exactly the declared platforms: a target on an unnamed
      # platform would have no environment, and a named platform the
      # declaration lacks is a typo or a stale line — dev never guesses
      # which.
      #
      # @param name [String] the target, for messages
      # @param platforms [Array<Lifecycle::Platform>] the declared list
      # @param target_hash [TargetHash]
      # @param builder [Lifecycle::BuilderSpec, nil] what an absent `deps:` defaults by
      # @return [PlatformBlocks] in the list's order
      # @raise [InvalidEnvironmentError]
      # @raise [InvalidGroupsError]
      # @raise [InvalidDependsOnError]
      sig do
        params(name: String, platforms: T::Array[Lifecycle::Platform], target_hash: TargetHash, builder: T.nilable(Lifecycle::BuilderSpec))
          .returns(PlatformBlocks)
      end
      def environment_map_blocks(name, platforms, target_hash, builder)
        references = T.cast(target_hash[ENVIRONMENT_KEY], T::Hash[T.untyped, T.untyped]).to_h do |platform_id, value|
          [parse_environment_platform(name, platform_id.to_s), parse_environment_reference(name, value)]
        end
        assert_environment_map_fits!(name, platforms, references)
        shared = parse_block_edges(name, target_hash.slice(DEPS_KEY, EXPORTS_KEY, DEPENDS_ON_KEY), builder, where: "")
        platforms.to_h do |platform|
          [platform, Lifecycle::TargetEdges.new(
            environment: references.fetch(platform),
            deps: shared.deps,
            exports: shared.exports,
            depends_on: shared.depends_on,
          )]
        end
      end

      # @param name [String] the target, for messages
      # @param platforms [Array<Lifecycle::Platform>] the declared list
      # @param references [Hash{Lifecycle::Platform => EnvironmentRef}] the map as parsed
      # @return [void]
      # @raise [InvalidEnvironmentError]
      sig { params(name: String, platforms: T::Array[Lifecycle::Platform], references: T::Hash[Lifecycle::Platform, EnvironmentRef]).void }
      def assert_environment_map_fits!(name, platforms, references)
        if platforms.empty?
          raise InvalidEnvironmentError,
            "target '#{name}' declares no platforms, so `#{ENVIRONMENT_KEY}:` takes one value, not one per platform " \
              "(got #{references.map { |platform, reference| "#{platform}: #{reference}" }.join(", ")})"
        end

        undeclared = references.keys - platforms
        missing = platforms - references.keys
        return if undeclared.empty? && missing.empty?

        faults = []
        faults << "names #{ids(undeclared)}, which the target does not declare" unless undeclared.empty?
        faults << "leaves out #{ids(missing)}" unless missing.empty?
        raise InvalidEnvironmentError,
          "target '#{name}': the per-platform `#{ENVIRONMENT_KEY}:` #{faults.join(" and ")} — name exactly its platforms " \
            "(#{ids(platforms)})"
      end

      # @param platforms [Array<Lifecycle::Platform>]
      # @return [String] the ids, comma-separated
      sig { params(platforms: T::Array[Lifecycle::Platform]).returns(String) }
      def ids(platforms)
        platforms.map(&:serialize).join(", ")
      end

      # Whether the entry spells its edges in the retired form: `platforms:`
      # as a list (or absent) beside `environment:` as a map. A map beside
      # a `platforms:` map is not it — that is an edge key beside the map,
      # refused as one.
      #
      # @param target_hash [TargetHash]
      # @return [Boolean]
      sig { params(target_hash: TargetHash).returns(T::Boolean) }
      def retired_environment_map?(target_hash)
        target_hash[ENVIRONMENT_KEY].is_a?(Hash) && !target_hash[PLATFORMS_KEY].is_a?(Hash)
      end

      # The four edge keys at the declaration level, as read.
      #
      # @param name [String] the target, for messages
      # @param target_hash [TargetHash]
      # @return [FlatEdges]
      # @raise [InvalidEnvironmentError]
      # @raise [InvalidGroupsError]
      # @raise [InvalidDependsOnError]
      sig { params(name: String, target_hash: TargetHash).returns(FlatEdges) }
      def parse_flat_edges(name, target_hash)
        FlatEdges.new(
          environment: parse_environment(name, target_hash, where: ""),
          deps: parse_groups(name, DEPS_KEY, target_hash, where: ""),
          exports: parse_groups(name, EXPORTS_KEY, target_hash, where: ""),
          depends_on: parse_depends_on(name, target_hash, where: ""),
        )
      end

      # One block's edges, settled: a key the block leaves out takes the
      # declaration's default, as the flat form's would.
      #
      # @param name [String] the target, for messages
      # @param block [TargetHash] the block's mapping
      # @param builder [Lifecycle::BuilderSpec, nil] what an absent `deps:` defaults by
      # @param where [String] the block, for messages
      # @return [Lifecycle::TargetEdges]
      # @raise [InvalidEnvironmentError]
      # @raise [InvalidGroupsError]
      # @raise [InvalidDependsOnError]
      sig { params(name: String, block: TargetHash, builder: T.nilable(Lifecycle::BuilderSpec), where: String).returns(Lifecycle::TargetEdges) }
      def parse_block_edges(name, block, builder, where:)
        Lifecycle::TargetEdges.new(
          environment: parse_environment(name, block, where:),
          deps: parse_groups(name, DEPS_KEY, block, where:) || Lifecycle::TargetDeclaration.default_deps(builder),
          exports: parse_groups(name, EXPORTS_KEY, block, where:) || Lifecycle::TargetDeclaration::DEFAULT_EXPORTS,
          depends_on: parse_depends_on(name, block, where:) || [],
        )
      end

      # A list of group names under +key+ (`deps:` or `exports:`), as
      # Deps::Scope names groups; absent is nil, for the caller to fill
      # with the declaration's default, and `[]` is the empty list.
      #
      # @param name [String] the target, for messages
      # @param key [String] DEPS_KEY or EXPORTS_KEY
      # @param target_hash [TargetHash] the entry, or one platform's block
      # @param where [String] the block, for messages; empty at the declaration level
      # @return [Array<Symbol>, nil]
      # @raise [InvalidGroupsError]
      sig { params(name: String, key: String, target_hash: TargetHash, where: String).returns(T.nilable(T::Array[Symbol])) }
      def parse_groups(name, key, target_hash, where:)
        return nil unless target_hash.key?(key)

        raw = target_hash[key]
        return raw.map(&:to_sym) if raw.is_a?(Array) && raw.all? { |group| group.is_a?(String) && !group.empty? }

        raise InvalidGroupsError,
          "target '#{name}': #{where}`#{key}:` is a list of group names from dependencies.rb (`[build, project]`), got #{raw.inspect}"
      end

      # The `depends_on:` list of target names, as declared; absent is nil.
      # Whether each names one declared target is Lifecycle::Closure's to say.
      #
      # @param name [String] the target, for messages
      # @param target_hash [TargetHash] the entry, or one platform's block
      # @param where [String] the block, for messages; empty at the declaration level
      # @return [Array<String>, nil]
      # @raise [InvalidDependsOnError]
      sig { params(name: String, target_hash: TargetHash, where: String).returns(T.nilable(T::Array[String])) }
      def parse_depends_on(name, target_hash, where:)
        return nil unless target_hash.key?(DEPENDS_ON_KEY)

        raw = target_hash[DEPENDS_ON_KEY]
        return raw if raw.is_a?(Array) && raw.all? { |target| target.is_a?(String) && !target.empty? }

        raise InvalidDependsOnError,
          "target '#{name}': #{where}`#{DEPENDS_ON_KEY}:` is a list of target names (`[snappy-editor-linux64]`), got #{raw.inspect}"
      end

      # The builder declaration: `builder: <command>`, or none. A mapping is
      # the built-in form, and dev has no built-in builder to name yet.
      #
      # @param name [String] the target, for messages
      # @param target_hash [TargetHash]
      # @return [Lifecycle::BuilderSpec, nil]
      # @raise [InvalidBuilderError]
      sig { params(name: String, target_hash: TargetHash).returns(T.nilable(Lifecycle::BuilderSpec)) }
      def parse_builder(name, target_hash)
        key = BUILDER_KEY
        return nil unless target_hash.key?(key)

        raw = target_hash[key]
        if raw.is_a?(Hash)
          raise InvalidBuilderError,
            "target '#{name}': `#{key}:` as a mapping names a built-in builder, and dev has none yet — " \
              "a builder is a script (`#{key}: ./bin/build`)"
        end

        Lifecycle::BuilderSpec::Script.new(command: command_line(name, key, raw, InvalidBuilderError))
      end

      # The launcher declaration: `run: <command>`, or none. A mapping would
      # be the built-in form, and dev has no built-in launcher to name.
      #
      # @param name [String] the target, for messages
      # @param target_hash [TargetHash]
      # @return [Lifecycle::LauncherSpec, nil]
      # @raise [InvalidRunError]
      sig { params(name: String, target_hash: TargetHash).returns(T.nilable(Lifecycle::LauncherSpec)) }
      def parse_launcher(name, target_hash)
        key = RUN_KEY
        return nil unless target_hash.key?(key)

        raw = target_hash[key]
        if raw.is_a?(Hash)
          raise InvalidRunError,
            "target '#{name}': `#{key}:` as a mapping names a built-in launcher, and dev has none — " \
              "a run is a command (`#{key}: ./bin/editor.sh`)"
        end

        Lifecycle::LauncherSpec::Script.new(command: command_line(name, key, raw, InvalidRunError))
      end

      # The packager declaration: `packager: <command>`, `packager: <name>`
      # or `packager: { <name>: { options } }`; dev's `archive` when absent.
      # A string naming a built-in is that built-in; any other string is a
      # script.
      #
      # @param name [String] the target, for messages
      # @param target_hash [TargetHash]
      # @return [Lifecycle::PackagerSpec]
      # @raise [InvalidPackagerError]
      sig { params(name: String, target_hash: TargetHash).returns(Lifecycle::PackagerSpec) }
      def parse_packager(name, target_hash)
        key = PACKAGER_KEY
        return Lifecycle::PackagerSpec::Archive.new unless target_hash.key?(key)

        raw = target_hash[key]
        case raw
        when Hash then builtin_packager(name, key, raw)
        when String
          return builtin_packager(name, key, { raw => {} }) if Lifecycle::PackagerSpec::BUILTIN_NAMES.include?(raw)

          Lifecycle::PackagerSpec::Script.new(command: command_line(name, key, raw, InvalidPackagerError))
        else
          raise InvalidPackagerError,
            "target '#{name}': `#{key}:` is a script's command line, a built-in's name " \
              "(#{Lifecycle::PackagerSpec::BUILTIN_NAMES.join(", ")}) or a mapping of one built-in's name to its options, " \
              "got #{raw.inspect}"
        end
      end

      # @param name [String] the target, for messages
      # @param key [String] the key the packager is declared under, for messages
      # @param raw [Hash] the built-in form: a one-key mapping of a
      #   built-in's name to its options
      # @return [Lifecycle::PackagerSpec]
      # @raise [InvalidPackagerError]
      sig { params(name: String, key: String, raw: T::Hash[T.untyped, T.untyped]).returns(Lifecycle::PackagerSpec) }
      def builtin_packager(name, key, raw)
        unless raw.size == 1 && raw.values.first.is_a?(Hash)
          raise InvalidPackagerError,
            "target '#{name}': `#{key}:` as a mapping is one built-in's name to its options " \
              "(`{ #{ARCHIVE_NAME}: { #{ARCHIVE_FORMAT_KEY}: tar, #{ARCHIVE_SPLIT_KEY}: 2GiB } }`), got #{raw.inspect}"
        end

        packager_name = raw.keys.first.to_s
        options = raw.values.first
        case packager_name
        when ARCHIVE_NAME
          Lifecycle::PackagerSpec::Archive.new(
            form: archive_form(name, options),
            files: archive_files(name, options),
            vendor: archive_vendor(name, options),
          )
        when AS_IS_NAME then Lifecycle::PackagerSpec::AsIs.new(kind: as_is_kind(name, options))
        when NONE_NAME then optionless(name, NONE_NAME, options, Lifecycle::PackagerSpec::None.new)
        when RUBYGEM_NAME then Lifecycle::PackagerSpec::Rubygem.new(gemspec: rubygem_gemspec(name, options))
        else
          raise InvalidPackagerError,
            "target '#{name}': unknown packager #{packager_name.inspect} (built-ins: #{Lifecycle::PackagerSpec::BUILTIN_NAMES.join(", ")})"
        end
      end

      # The `environment:` value as declared — one reference, unresolved:
      # the lock is the composition root's to consult. The retired map
      # form never reaches here (parse_platforms reads it into blocks), so
      # a mapping is refused as any other non-name is.
      #
      # @param name [String] the target, for messages
      # @param target_hash [TargetHash] the entry, or one platform's block
      # @param where [String] the block, for messages; empty at the declaration level
      # @return [EnvironmentRef, nil] nil when absent
      # @raise [InvalidEnvironmentError]
      sig { params(name: String, target_hash: TargetHash, where: String).returns(T.nilable(EnvironmentRef)) }
      def parse_environment(name, target_hash, where:)
        return nil unless target_hash.key?(ENVIRONMENT_KEY)

        parse_environment_reference(name, target_hash[ENVIRONMENT_KEY], where:)
      end

      # @param name [String] the target, for messages
      # @param options [Hash] the `archive:` options: `format`, `split`, `vendor`, `files`
      # @return [Lifecycle::Archive::Form]
      # @raise [InvalidPackagerError]
      sig { params(name: String, options: T::Hash[T.untyped, T.untyped]).returns(Lifecycle::Archive::Form) }
      def archive_form(name, options)
        unknown = options.keys.map(&:to_s) - ARCHIVE_OPTION_KEYS
        unless unknown.empty?
          raise InvalidPackagerError,
            "target '#{name}': #{ARCHIVE_NAME} takes #{ARCHIVE_OPTION_KEYS.join(", ")}, not #{unknown.join(", ")}"
        end

        split = options[ARCHIVE_SPLIT_KEY]
        format = options[ARCHIVE_FORMAT_KEY]
        # `split:` alone means the tar form: zip has none, and the plan's own
        # example (`{ archive: { split: 2GiB } }`) writes it that way.
        format = Lifecycle::Archive::Format::Tar.serialize if format.nil? && !split.nil?
        Lifecycle::Archive::Form.for(
          format: format.nil? ? Lifecycle::Archive::Format::Zip : Lifecycle::Archive::Format.parse(format.to_s),
          split: split.nil? ? nil : Lifecycle::ByteSize.parse(split.to_s),
        )
      rescue Lifecycle::Archive::UnknownFormatError, Lifecycle::ByteSize::InvalidByteSizeError,
             Lifecycle::Archive::SplitNeedsTarError => e
        raise InvalidPackagerError, "target '#{name}': #{ARCHIVE_NAME}: #{e.message}"
      end

      # The `kind:` option of `as-is`: what the builder leaves in the
      # stage, so a channel's contract is checked at load. Absent, unknown.
      #
      # @param name [String] the target, for messages
      # @param options [Hash] the `as-is:` options
      # @return [Lifecycle::ArtifactKind, nil]
      # @raise [InvalidPackagerError]
      sig { params(name: String, options: T::Hash[T.untyped, T.untyped]).returns(T.nilable(Lifecycle::ArtifactKind)) }
      def as_is_kind(name, options)
        only_options(name, AS_IS_NAME, options, [AS_IS_KIND_KEY])
        kind = options[AS_IS_KIND_KEY]
        return nil if kind.nil?

        Lifecycle::ArtifactKind.try_deserialize(kind.to_s) ||
          raise(InvalidPackagerError,
            "target '#{name}': #{AS_IS_NAME}: unknown artifact kind #{kind.to_s.inspect} " \
              "(#{Lifecycle::ArtifactKind.values.map(&:serialize).join(", ")})")
      end

      # The `gemspec:` option of `rubygem`: a path in the stage. Absent,
      # the packager finds the one `*.gemspec` at the stage's root.
      #
      # @param name [String] the target, for messages
      # @param options [Hash] the `rubygem:` options
      # @return [String, nil]
      # @raise [InvalidPackagerError]
      sig { params(name: String, options: T::Hash[T.untyped, T.untyped]).returns(T.nilable(String)) }
      def rubygem_gemspec(name, options)
        only_options(name, RUBYGEM_NAME, options, [RUBYGEM_GEMSPEC_KEY])
        gemspec = options[RUBYGEM_GEMSPEC_KEY]
        return nil if gemspec.nil?
        return gemspec if gemspec.is_a?(String) && !gemspec.empty?

        raise InvalidPackagerError, "target '#{name}': #{RUBYGEM_NAME}: `#{RUBYGEM_GEMSPEC_KEY}:` is a path, got #{gemspec.inspect}"
      end

      # @param name [String] the target, for messages
      # @param packager_name [String] the built-in, for messages
      # @param options [Hash] what was declared
      # @param keys [Array<String>] what the built-in takes
      # @raise [InvalidPackagerError] naming the keys it does not
      sig { params(name: String, packager_name: String, options: T::Hash[T.untyped, T.untyped], keys: T::Array[String]).void }
      def only_options(name, packager_name, options, keys)
        unknown = options.keys.map(&:to_s) - keys
        return if unknown.empty?

        raise InvalidPackagerError, "target '#{name}': #{packager_name} takes #{keys.join(", ")}, not #{unknown.join(", ")}"
      end

      # The `vendor:` option: a YAML boolean, absent meaning false.
      #
      # @param name [String] the target, for messages
      # @param options [Hash] the `archive:` options
      # @return [Boolean]
      # @raise [InvalidPackagerError]
      sig { params(name: String, options: T::Hash[T.untyped, T.untyped]).returns(T::Boolean) }
      def archive_vendor(name, options)
        vendor = options.fetch(ARCHIVE_VENDOR_KEY, false)
        return vendor if vendor == true || vendor == false

        raise InvalidPackagerError,
          "target '#{name}': #{ARCHIVE_NAME}: `#{ARCHIVE_VENDOR_KEY}:` is true or false, got #{vendor.inspect}"
      end

      # The `files:` option: a list of gitignore-syntax patterns, absent
      # meaning the whole install.
      #
      # @param name [String] the target, for messages
      # @param options [Hash] the `archive:` options
      # @return [Lifecycle::FileSelection]
      # @raise [InvalidPackagerError]
      sig { params(name: String, options: T::Hash[T.untyped, T.untyped]).returns(Lifecycle::FileSelection) }
      def archive_files(name, options)
        return Lifecycle::FileSelection.all unless options.key?(ARCHIVE_FILES_KEY)

        files = options[ARCHIVE_FILES_KEY]
        unless files.is_a?(Array) && !files.empty? && files.all?(String)
          raise InvalidPackagerError,
            "target '#{name}': #{ARCHIVE_NAME}: `#{ARCHIVE_FILES_KEY}:` is a list of patterns " \
              "(`[bin, lib, VERSION]`), got #{files.inspect}"
        end

        Lifecycle::FileSelection.parse(files)
      rescue Lifecycle::FilePattern::InvalidFilePatternError => e
        raise InvalidPackagerError, "target '#{name}': #{ARCHIVE_NAME}: `#{ARCHIVE_FILES_KEY}:` #{e.message}"
      end

      # @param name [String] the target, for messages
      # @param packager_name [String]
      # @param options [Hash] must be empty
      # @param spec [Lifecycle::PackagerSpec] the declaration when it is
      # @return [Lifecycle::PackagerSpec]
      # @raise [InvalidPackagerError]
      sig do
        params(name: String, packager_name: String, options: T::Hash[T.untyped, T.untyped], spec: Lifecycle::PackagerSpec)
          .returns(Lifecycle::PackagerSpec)
      end
      def optionless(name, packager_name, options, spec)
        return spec if options.empty?

        raise InvalidPackagerError, "target '#{name}': #{packager_name} takes no options, got #{options.keys.join(", ")}"
      end

      # A port's script form: a non-empty string.
      #
      # @param name [String] the target, for messages
      # @param key [String] the key the port is declared under, for messages
      # @param raw [Object]
      # @param error_class [Class] InvalidBuilderError, InvalidRunError or InvalidPackagerError
      # @return [String]
      sig { params(name: String, key: String, raw: T.untyped, error_class: T.class_of(ArgumentError)).returns(String) }
      def command_line(name, key, raw, error_class)
        return raw if raw.is_a?(String) && !raw.strip.empty?

        raise error_class, "target '#{name}': `#{key}:` must be a command line, got #{raw.inspect}"
      end

      # @param name [String] the target, for messages
      # @param raw [Object] one `environment:` value, or one of the retired mapping's values
      # @param where [String] the block, for messages; empty at the declaration level
      # @return [EnvironmentRef]
      # @raise [InvalidEnvironmentError]
      sig { params(name: String, raw: T.untyped, where: String).returns(EnvironmentRef) }
      def parse_environment_reference(name, raw, where: "")
        unless raw.is_a?(String) && !raw.empty?
          raise InvalidEnvironmentError,
            "target '#{name}': #{where}'#{ENVIRONMENT_KEY}' must name an image block or be '#{EnvironmentRef::HOST}' — " \
              "one value, at the declaration level or inside each `#{PLATFORMS_KEY}:` block — got #{raw.inspect}"
        end
        EnvironmentRef.parse(raw)
      end

      # @param name [String] the target, for messages
      # @param id [String] a key of the retired per-platform mapping
      # @return [Lifecycle::Platform]
      # @raise [InvalidEnvironmentError] naming the target and listing the set
      sig { params(name: String, id: String).returns(Lifecycle::Platform) }
      def parse_environment_platform(name, id)
        Lifecycle::Platform.parse(id)
      rescue Lifecycle::UnknownPlatformError => e
        raise InvalidEnvironmentError, "target '#{name}': '#{ENVIRONMENT_KEY}': #{e.message}"
      end

      # The ids an axis lists; absent means the axis is not declared.
      #
      # @param name [String] the target, for messages
      # @param key [String] PLATFORMS_KEY or CONFIGS_KEY
      # @param raw [Object] the axis value as YAML delivered it
      # @return [Array<String>]
      # @raise [InvalidAxisError]
      sig { params(name: String, key: String, raw: T.untyped).returns(T::Array[String]) }
      def axis_ids(name, key, raw)
        return [] if raw.nil?
        return raw if raw.is_a?(Array) && raw.all?(String)

        raise InvalidAxisError, "target '#{name}': '#{key}' must be a list of ids, got #{raw.inspect}"
      end

      # @param name [String] the target, for messages
      # @param id [String]
      # @return [Lifecycle::Platform]
      # @raise [InvalidAxisError] naming the target and listing the set
      sig { params(name: String, id: String).returns(Lifecycle::Platform) }
      def parse_platform(name, id)
        Lifecycle::Platform.parse(id)
      rescue Lifecycle::UnknownPlatformError => e
        raise InvalidAxisError, "target '#{name}': #{PLATFORMS_KEY}: #{e.message}"
      end

      # @param name [String] the target, for messages
      # @param id [String]
      # @return [Lifecycle::Config]
      # @raise [InvalidAxisError] naming the target and listing the set
      sig { params(name: String, id: String).returns(Lifecycle::Config) }
      def parse_config(name, id)
        Lifecycle::Config.parse(id)
      rescue Lifecycle::UnknownConfigError => e
        raise InvalidAxisError, "target '#{name}': #{CONFIGS_KEY}: #{e.message}"
      end
    end
  end
end
