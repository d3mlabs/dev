# typed: strict
# frozen_string_literal: true

require "pathname"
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
    # a one-key mapping of that name to its options is the built-in. dev's
    # one builder is `fleet` (`{ fleet: { pools: pools.yml } }` with its
    # option); it has no built-in launcher; its packagers are `archive` (the
    # default, `{ archive: { format: tar, split: 2GiB, files: [bin, lib],
    # vendor: true } }` with options), `as-is`, `none` and `rubygem`. The rules a single target
    # owns (its name's shape and suffix, duplicate axis values, an edge key
    # beside a `platforms:` map) are TargetDeclaration's and surface from
    # its constructor; the rules that span targets and commands are
    # ProjectManifestLoader's.
    #
    # The edges — `environment:` as a name, `deps:` and `exports:` as lists
    # of group names, `depends_on:` and `carries:` as lists of target names — are read as
    # declared and left unresolved: a group is the lock's to admit and a
    # target name resolves only over every declaration, so both are
    # Lifecycle::Closure's, built by the composition root. They live at the
    # declaration level when `platforms:` is absent or a list, shared by
    # every platform, or inside each block when `platforms:` is a map of
    # platform id to the five keys (Lifecycle::TargetEdges). Absent, the
    # declaration's defaults apply wherever the keys live
    # (TargetDeclaration.default_deps, DEFAULT_EXPORTS): the declaration
    # fills the flat form's, this parser a block's; declared empty they
    # are empty.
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

      # A `platforms:` map whose block is not a mapping of the five edge
      # keys — a bare value, or a key that is the declaration's.
      class InvalidPlatformBlockError < ArgumentError; end

      # `environment:` that is not a name.
      class InvalidEnvironmentError < ArgumentError; end

      # `builder:` that is neither a script's non-empty command line nor a
      # built-in: a mapping naming no built-in, or carrying options that
      # are not the built-in's.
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

      # `depends_on:` or `carries:` that is not a list of target names.
      class InvalidDependsOnError < ArgumentError; end

      PLATFORMS_KEY = "platforms"
      CONFIGS_KEY = "configs"
      ENVIRONMENT_KEY = "environment"
      DEPS_KEY = "deps"
      EXPORTS_KEY = "exports"
      DEPENDS_ON_KEY = "depends_on"
      CARRIES_KEY = "carries"
      BUILDER_KEY = "builder"
      RUN_KEY = "run"
      PACKAGER_KEY = "packager"
      ARCHIVE_NAME = "archive"
      AS_IS_NAME = "as-is"
      AS_IS_KIND_KEY = "kind"
      NONE_NAME = "none"
      RUBYGEM_NAME = "rubygem"
      FLEET_NAME = Lifecycle::BuilderSpec::Fleet::NAME
      FLEET_POOLS_KEY = Lifecycle::BuilderSpec::Fleet::POOLS_KEY
      FLEET_OPTION_KEYS = T.let([FLEET_POOLS_KEY].freeze, T::Array[String])
      RUBYGEM_GEMSPEC_KEY = "gemspec"
      RUBYGEM_NAME_KEY = "name"
      RUBYGEM_ROOT_KEY = "root"
      RUBYGEM_OPTION_KEYS = T.let(["files", RUBYGEM_NAME_KEY, RUBYGEM_ROOT_KEY].freeze, T::Array[String])
      ARCHIVE_FORMAT_KEY = "format"
      ARCHIVE_SPLIT_KEY = "split"
      ARCHIVE_VENDOR_KEY = "vendor"
      ARCHIVE_FILES_KEY = "files"
      ARCHIVE_OPTION_KEYS = T.let(
        [ARCHIVE_FORMAT_KEY, ARCHIVE_SPLIT_KEY, ARCHIVE_VENDOR_KEY, ARCHIVE_FILES_KEY].freeze,
        T::Array[String],
      )
      # What a `platforms:` block holds: the five edge keys and nothing else.
      BLOCK_KEYS = T.let([ENVIRONMENT_KEY, DEPS_KEY, EXPORTS_KEY, DEPENDS_ON_KEY, CARRIES_KEY].freeze, T::Array[String])

      TargetHash = T.type_alias { T::Hash[String, T.untyped] }
      PlatformBlocks = T.type_alias { T::Hash[Lifecycle::Platform, Lifecycle::TargetEdges] }

      # The five edge keys at the declaration level, as read: nil where
      # the key is absent, for the declaration to fill with its default —
      # or to refuse beside a `platforms:` map, where a value means the
      # key was spelled.
      class FlatEdges < T::Struct
        const :environment, T.nilable(EnvironmentRef), default: nil
        const :deps, T.nilable(T::Array[Symbol]), default: nil
        const :exports, T.nilable(T::Array[Symbol]), default: nil
        const :depends_on, T.nilable(T::Array[String]), default: nil
        const :carries, T.nilable(T::Array[String]), default: nil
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
                "(desc, platforms, configs, environment, builder, run, packager, deps, exports, depends_on, carries)"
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
        # The five edge keys as read — absent is nil, and the declaration
        # fills its own defaults, or refuses a key beside a `platforms:` map.
        flat = parse_flat_edges(name, target_hash)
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
          carries: flat.carries,
        )
      end

      private

      # The `platforms:` key in either shape: a list of ids, the edges
      # being the declaration's; or a map of id → block.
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

        axis_ids(name, PLATFORMS_KEY, raw).map { |id| parse_platform(name, id) }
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

      # The five edge keys at the declaration level, as read.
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
          depends_on: parse_targets(name, DEPENDS_ON_KEY, target_hash, where: ""),
          carries: parse_targets(name, CARRIES_KEY, target_hash, where: ""),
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
          depends_on: parse_targets(name, DEPENDS_ON_KEY, block, where:) || [],
          carries: parse_targets(name, CARRIES_KEY, block, where:) || [],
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

      # A list of target names under +key+ (`depends_on:` or `carries:`),
      # as declared; absent is nil. Whether each names one declared target
      # is Lifecycle::Closure's to say.
      #
      # @param name [String] the target, for messages
      # @param key [String] DEPENDS_ON_KEY or CARRIES_KEY
      # @param target_hash [TargetHash] the entry, or one platform's block
      # @param where [String] the block, for messages; empty at the declaration level
      # @return [Array<String>, nil]
      # @raise [InvalidDependsOnError]
      sig { params(name: String, key: String, target_hash: TargetHash, where: String).returns(T.nilable(T::Array[String])) }
      def parse_targets(name, key, target_hash, where:)
        return nil unless target_hash.key?(key)

        raw = target_hash[key]
        return raw if raw.is_a?(Array) && raw.all? { |target| target.is_a?(String) && !target.empty? }

        raise InvalidDependsOnError,
          "target '#{name}': #{where}`#{key}:` is a list of target names (`[snappy-editor-linux64]`), got #{raw.inspect}"
      end

      # The builder declaration: `builder: <command>`, `builder: <name>` or
      # `builder: { <name>: { options } }`; none when absent. A string
      # naming a built-in is that built-in; any other string is a script.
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
        case raw
        when Hash then builtin_builder(name, key, raw)
        when String
          return builtin_builder(name, key, { raw => {} }) if Lifecycle::BuilderSpec::BUILTIN_NAMES.include?(raw)

          Lifecycle::BuilderSpec::Script.new(command: command_line(name, key, raw, InvalidBuilderError))
        else
          raise InvalidBuilderError,
            "target '#{name}': `#{key}:` is a script's command line, a built-in's name " \
              "(#{Lifecycle::BuilderSpec::BUILTIN_NAMES.join(", ")}) or a mapping of one built-in's name to its options, " \
              "got #{raw.inspect}"
        end
      end

      # @param name [String] the target, for messages
      # @param key [String] the key the builder is declared under, for messages
      # @param raw [Hash] the built-in form: a one-key mapping of a
      #   built-in's name to its options
      # @return [Lifecycle::BuilderSpec]
      # @raise [InvalidBuilderError]
      sig { params(name: String, key: String, raw: T::Hash[T.untyped, T.untyped]).returns(Lifecycle::BuilderSpec) }
      def builtin_builder(name, key, raw)
        unless raw.size == 1 && raw.values.first.is_a?(Hash)
          raise InvalidBuilderError,
            "target '#{name}': `#{key}:` as a mapping is one built-in's name to its options " \
              "(`{ #{FLEET_NAME}: { #{FLEET_POOLS_KEY}: pools.yml } }`), got #{raw.inspect}"
        end

        builder_name = raw.keys.first.to_s
        options = raw.values.first
        case builder_name
        when FLEET_NAME then fleet(name, options)
        else
          raise InvalidBuilderError,
            "target '#{name}': unknown builder #{builder_name.inspect} (built-ins: #{Lifecycle::BuilderSpec::BUILTIN_NAMES.join(", ")})"
        end
      end

      # `fleet`'s options (plans#105): `pools:` the pools file, relative to
      # the project root, `pools.yml` when omitted.
      #
      # @param name [String] the target
      # @param options [Hash] the `fleet:` options
      # @return [Lifecycle::BuilderSpec::Fleet]
      # @raise [InvalidBuilderError]
      sig { params(name: String, options: T::Hash[T.untyped, T.untyped]).returns(Lifecycle::BuilderSpec::Fleet) }
      def fleet(name, options)
        unknown = options.keys.map(&:to_s) - FLEET_OPTION_KEYS
        unless unknown.empty?
          raise InvalidBuilderError, "target '#{name}': #{FLEET_NAME} takes #{FLEET_OPTION_KEYS.join(", ")}, not #{unknown.join(", ")}"
        end
        return Lifecycle::BuilderSpec::Fleet.new unless options.key?(FLEET_POOLS_KEY)

        pools = options[FLEET_POOLS_KEY]
        unless inside_project?(pools)
          raise InvalidBuilderError,
            "target '#{name}': #{FLEET_NAME}: `#{FLEET_POOLS_KEY}:` is a file inside the project, relative to its root " \
              "(`fleet/pools.yml`), got #{pools.inspect}"
        end

        Lifecycle::BuilderSpec::Fleet.new(pools: Pathname.new(pools))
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
        when RUBYGEM_NAME then rubygem(name, options)
        else
          raise InvalidPackagerError,
            "target '#{name}': unknown packager #{packager_name.inspect} (built-ins: #{Lifecycle::PackagerSpec::BUILTIN_NAMES.join(", ")})"
        end
      end

      # The `environment:` value as declared — one reference, unresolved:
      # the lock is the composition root's to consult.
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

      # `rubygem`'s options (dev#941): `name:` the gem's name, the target's
      # when omitted; `root:` the gem's directory inside the project, `.`
      # when omitted; `files:` its selection in the archive's grammar, the
      # whole root when omitted. The retired `gemspec:` is refused naming
      # what replaced it: the gemspec is `<root>/<name>.gemspec`.
      #
      # @param name [String] the target
      # @param options [Hash] the `rubygem:` options
      # @return [Lifecycle::PackagerSpec::Rubygem]
      # @raise [InvalidPackagerError]
      sig { params(name: String, options: T::Hash[T.untyped, T.untyped]).returns(Lifecycle::PackagerSpec::Rubygem) }
      def rubygem(name, options)
        if options.key?(RUBYGEM_GEMSPEC_KEY)
          raise InvalidPackagerError,
            "target '#{name}': #{RUBYGEM_NAME}: `#{RUBYGEM_GEMSPEC_KEY}:` is retired: the gemspec is `<root>/<name>.gemspec`; " \
              "declare `#{RUBYGEM_NAME_KEY}:` and `#{RUBYGEM_ROOT_KEY}:` (`{ #{RUBYGEM_NAME}: { #{RUBYGEM_NAME_KEY}: ast_transform, #{RUBYGEM_ROOT_KEY}: gems/x } }`)"
        end

        only_options(name, RUBYGEM_NAME, options, RUBYGEM_OPTION_KEYS)
        Lifecycle::PackagerSpec::Rubygem.new(
          name: rubygem_name(name, options),
          root: rubygem_root(name, options),
          files: packager_files(name, RUBYGEM_NAME, options),
        )
      end

      # @param name [String] the target
      # @param options [Hash] the `rubygem:` options
      # @return [String] the gem's name
      # @raise [InvalidPackagerError]
      sig { params(name: String, options: T::Hash[T.untyped, T.untyped]).returns(String) }
      def rubygem_name(name, options)
        return name unless options.key?(RUBYGEM_NAME_KEY)

        gem_name = options[RUBYGEM_NAME_KEY]
        return gem_name if gem_name.is_a?(String) && gem_name.match?(/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/)

        raise InvalidPackagerError,
          "target '#{name}': #{RUBYGEM_NAME}: `#{RUBYGEM_NAME_KEY}:` is a gem name (letters, digits, `_`, `-`, `.`), got #{gem_name.inspect}"
      end

      # @param name [String] the target
      # @param options [Hash] the `rubygem:` options
      # @return [String] the gem's directory, relative to the project root
      # @raise [InvalidPackagerError]
      sig { params(name: String, options: T::Hash[T.untyped, T.untyped]).returns(String) }
      def rubygem_root(name, options)
        return Lifecycle::PackagerSpec::Rubygem::ROOT unless options.key?(RUBYGEM_ROOT_KEY)

        root = options[RUBYGEM_ROOT_KEY]
        return root if inside_project?(root)

        raise InvalidPackagerError,
          "target '#{name}': #{RUBYGEM_NAME}: `#{RUBYGEM_ROOT_KEY}:` is a directory inside the project, relative to its root " \
            "(`gems/x`), got #{root.inspect}"
      end

      # Whether a declared path stays inside the project: relative,
      # non-empty, with no `..` or empty segment.
      #
      # @param path [Object] what was declared
      # @return [Boolean]
      sig { params(path: T.untyped).returns(T::Boolean) }
      def inside_project?(path)
        return false unless path.is_a?(String)

        !path.empty? && !path.start_with?("/") && path.split("/").none? { |segment| segment.empty? || segment == ".." }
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
        packager_files(name, ARCHIVE_NAME, options)
      end

      # The `files:` option of a built-in that selects what ships: the
      # archive's and the rubygem's, one grammar (Lifecycle::FileSelection).
      #
      # @param name [String] the target, for messages
      # @param packager_name [String] the built-in, for messages
      # @param options [Hash] the built-in's options
      # @return [Lifecycle::FileSelection] the identity when absent
      # @raise [InvalidPackagerError]
      sig { params(name: String, packager_name: String, options: T::Hash[T.untyped, T.untyped]).returns(Lifecycle::FileSelection) }
      def packager_files(name, packager_name, options)
        return Lifecycle::FileSelection.all unless options.key?(ARCHIVE_FILES_KEY)

        files = options[ARCHIVE_FILES_KEY]
        unless files.is_a?(Array) && !files.empty? && files.all?(String)
          raise InvalidPackagerError,
            "target '#{name}': #{packager_name}: `#{ARCHIVE_FILES_KEY}:` is a list of patterns " \
              "(`[bin, lib, VERSION]`), got #{files.inspect}"
        end

        Lifecycle::FileSelection.parse(files)
      rescue Lifecycle::FilePattern::InvalidFilePatternError => e
        raise InvalidPackagerError, "target '#{name}': #{packager_name}: `#{ARCHIVE_FILES_KEY}:` #{e.message}"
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
      # @param raw [Object] one `environment:` value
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
