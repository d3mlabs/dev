# typed: strict
# frozen_string_literal: true

require "pathname"
require "yaml"
require "dev/engine_resources"
require "dev/environment_ref"
require "dev/lifecycle"
require_relative "channel_parser"
require_relative "check_parser"
require_relative "command_parser"
require_relative "coverage_parser"
require_relative "lifecycle_fault"
require_relative "project_manifest"
require_relative "release_parser"
require_relative "runner_role_parser"
require_relative "target_declaration_parser"

module Dev
  module Cli
    # The boundary coercion for dev.yml: #load parses it once and rejects
    # the removed keys at parse time (`ruby:`, the `build.container` block
    # with every command's `container:` flag, and every command's
    # `runs_on:`), each with where it went. dependencies.rb is not read
    # here; only the deps commands evaluate that file.
    # file.
    #
    # With `targets:` declared it also holds the rules that span
    # targets and commands: `build` and `package` are derived from the
    # targets, so a project may not declare them as commands; no command may
    # be named like a build, so a positional `dev build <target>` is never
    # ambiguous; and `commands: deploy:` is the project's channels — lifted
    # out of the command tree into the manifest's `channels` (ChannelParser),
    # since `deploy` is derived from them; and `commands: release:` is what a
    # release contains — lifted the same way into the manifest's `release`
    # (ReleaseParser), since `release <version>` is derived from it; and a
    # `commands: test:` or `commands: style:` carrying `target:` is a check
    # that runs a target — lifted the same way into the manifest's `checks`
    # (CheckParser), while either without `target:` stays a command. All are
    # vacuous without targets — the derived verbs do not exist then, and a
    # project's own `build:`, `deploy:` or `release:` is a plain command —
    # except that a `deploy` child shaped like a channel (`targets:`), a
    # `release` shaped like a declaration (`targets:`), or a `test`/`style`
    # shaped like a check (`target:`), without any target to name is refused
    # with the fix named, rather than silently kept as a command. `target:`
    # on any other command is refused: only the two checks carry it.
    #
    # The lifecycle half — `targets:` with the channels and release derived
    # from it — is the half of dev.yml that grows a grammar, and a dev.yml
    # is read by devs older than the key it just gained: in dev's own
    # checkout the installed dev runs `dev up` on it before the checkout's
    # dev can (bin/dev), and in any project an older dev `dev up`s a
    # newer dev.yml until its own upgrade lands. So a lifecycle
    # declaration this dev cannot read does not fail the load: the
    # vocabulary's refusal is kept as the manifest's LifecycleFault, the
    # three derived fields stay empty, and the verbs the declaration
    # implies refuse with it when asked (Runner, Builtins::FaultedVerbCommand).
    # The rules that need only the key's presence — `deploy` and `release`
    # leaving the command tree, `commands: build:` refused — hold either
    # way; the one that needs the parsed targets (a command named like a
    # build) is the readable path's alone.
    #
    # Stateless: reusable across manifests, inputs arrive as method arguments.
    class ProjectManifestLoader
      extend T::Sig

      # The lifecycle half of dev.yml as this dev read it: the targets with
      # what derives from them, or — when the vocabulary refused — nothing
      # of them and the fault.
      class LifecycleSection < T::Struct
        extend T::Sig

        const :targets, T::Hash[String, Lifecycle::TargetDeclaration]
        const :channels, T::Hash[String, Lifecycle::Channel]
        const :release, T.nilable(Lifecycle::ReleaseTargets)
        const :checks, T::Hash[String, Lifecycle::TargetPattern]
        const :fault, T.nilable(LifecycleFault)

        # Whether `targets:` is declared at all, readable or not — what
        # lifts `deploy` and `release` out of the command tree and forbids
        # `commands: build:`. A declared-but-empty `targets: {}` is none.
        #
        # @return [Boolean]
        sig { returns(T::Boolean) }
        def declared?
          targets.any? || !fault.nil?
        end
      end

      # Raised when dev.yml still carries the removed `ruby:` key. The
      # toolchain is a project dependency and is declared only in
      # dependencies.rb. RuntimeError so the CLI boundary reports it as a
      # clean `dev:` error.
      class UnsupportedDevYamlRubyError < RuntimeError; end

      # Raised when dev.yml still carries a retired key: the
      # `build.container` block and a command's `container:` flag (the
      # environment is the lock's `image` block), or a command's `runs_on:`
      # (the key is `environment:`). The message lists each key with its
      # migration. RuntimeError so the CLI boundary reports it as a clean
      # `dev:` error.
      class RetiredKeysError < RuntimeError; end

      # Raised when a project with `targets:` declares `commands: build:` or
      # `commands: package:`: the verbs are derived from the targets, and
      # what the project wanted to run is a target's builder.
      class DerivedCommandDeclaredError < RuntimeError; end

      # Raised when a project with `targets:` names a command like one of its
      # builds (or a pattern over them): `dev build <target>` is positional,
      # so the two vocabularies may not overlap.
      class TargetNamedCommandError < RuntimeError; end

      # Raised when a `deploy` child declares `targets:` (the shape of a
      # channel) in a project that declares no `targets:` at the top level:
      # there is no build for it to accept.
      class ChannelWithoutTargetsError < RuntimeError; end

      # Raised when `release` declares `targets:` (the shape of a release
      # declaration) in a project that declares no `targets:` at the top
      # level: there is no build for a release to contain.
      class ReleaseWithoutTargetsError < RuntimeError; end

      # Raised when `test` or `style` declares `target:` (the shape of a
      # check) in a project that declares no `targets:` at the top level:
      # there is no target for the check to run.
      class CheckWithoutTargetsError < RuntimeError; end

      # Raised when a command other than `test` or `style` declares
      # `target:`: only the two checks run a target in a verb's place.
      class TargetOnCommandError < RuntimeError; end

      # A channel ships a target the release does not carry: its live track
      # (`deploy <channel> --release V`) would find nothing to ship.
      class ChannelOutsideReleaseError < RuntimeError; end

      # The verbs `targets:` derives; a project may not declare them.
      DERIVED_COMMANDS = T.let(["build", "run", "package"].freeze, T::Array[String])

      # The key `runs_on:` became: the command parser's key, named here for
      # the migration messages.
      ENVIRONMENT_KEY = CommandParser::ENVIRONMENT_KEY
      # The retired spelling of ENVIRONMENT_KEY.
      RUNS_ON_KEY = "runs_on"

      # What each key of the retired `build.container` block became.
      BLOCK_KEY_MIGRATIONS = T.let(
        {
          "image" => "delete it — the image is the lock's `image` pin",
          "registry" => "delete it — `registry:` on the `image` block, if not the floor's",
          "persist" => "`persist true` in the `image` block",
          "volumes" => "`volume \"…\"` lines in the `image` block",
          "run_env" => "`run_env \"VAR\" => \"ns/key\"` lines in the `image` block",
          "resources" => "`engine:` at the top level of dev.yml",
        }.freeze,
        T::Hash[String, String],
      )
      # The block's keys that fed the Dockerfile build and have no successor.
      GONE_WITH_THE_DOCKERFILE = "delete it — the Dockerfile path is gone"

      # The retired spellings of a target's port keys → the key each became
      # (dev#692); the value under either is unchanged.
      RETIRED_PORT_KEYS = T.let(
        { "build" => TargetDeclarationParser::BUILDER_KEY, "package" => TargetDeclarationParser::PACKAGER_KEY }.freeze,
        T::Hash[String, String],
      )

      sig do
        params(
          command_parser: CommandParser,
          target_parser: TargetDeclarationParser,
          channel_parser: ChannelParser,
          release_parser: ReleaseParser,
          check_parser: CheckParser,
          runner_role_parser: RunnerRoleParser,
          coverage_parser: CoverageParser,
        ).void
      end
      def initialize(command_parser: CommandParser.new, target_parser: TargetDeclarationParser.new, channel_parser: ChannelParser.new,
                     release_parser: ReleaseParser.new, check_parser: CheckParser.new, runner_role_parser: RunnerRoleParser.new,
                     coverage_parser: CoverageParser.new)
        @command_parser = command_parser
        @target_parser = target_parser
        @channel_parser = channel_parser
        @release_parser = release_parser
        @check_parser = check_parser
        @runner_role_parser = runner_role_parser
        @coverage_parser = coverage_parser
      end

      # Parse dev.yml into a manifest.
      #
      # @param dev_yml_path [Pathname]
      # @return [ProjectManifest]
      # @raise [UnsupportedDevYamlRubyError] when dev.yml carries the removed
      #   `ruby:` key
      # @raise [RetiredKeysError] when dev.yml carries `build.container`, a
      #   command's `container:` flag or a command's `runs_on:`
      # @raise [DerivedCommandDeclaredError] when `targets:` is declared
      #   beside `commands: build:`, `commands: run:` or `commands: package:`
      # @raise [TargetNamedCommandError] when `targets:` is declared and a
      #   command is named like one of its builds
      # @raise [ChannelWithoutTargetsError] when a `deploy` child declares
      #   `targets:` and the project declares none
      # @raise [ReleaseWithoutTargetsError] when `release` declares
      #   `targets:` and the project declares none
      # @raise [CheckWithoutTargetsError] when `test` or `style` declares
      #   `target:` and the project declares none
      # @raise [TargetOnCommandError] when a command other than `test` or
      #   `style` declares `target:`
      # @raise [CoverageParser::InvalidCoverageError, CoverageParser::UnknownCoverageKeyError,
      #   CoverageParser::InvalidReportError] when `coverage:` is not `false`
      #   or a list of reports with the paths each covers
      sig { params(dev_yml_path: Pathname).returns(ProjectManifest) }
      def load(dev_yml_path)
        yaml = YAML.load_file(dev_yml_path)
        reject_removed_ruby_key(yaml)
        reject_retired_keys(yaml)
        warn_retired_runner_key(yaml)
        raw_commands = yaml["commands"] || {}
        reject_target_on_commands(raw_commands)
        lifecycle = parse_lifecycle(yaml["targets"], raw_commands)
        # Once targets are declared, `deploy` is the channels', `release`
        # the declaration's and a `test`/`style` with `target:` a check —
        # none a command, whether or not this dev could read them.
        raw_commands = raw_commands.except(*lifted_commands(raw_commands)) if lifecycle.declared?
        commands = T.let(
          raw_commands.to_h { |name, h| [name.to_s, @command_parser.parse([name.to_s], h)] },
          T::Hash[String, ProjectNode],
        )
        reject_derived_commands(commands, targets_declared: lifecycle.declared?)
        reject_build_named_commands(commands, lifecycle.targets)
        ProjectManifest.new(
          name: T.cast(yaml["name"], String),
          commands:,
          targets: lifecycle.targets,
          channels: lifecycle.channels,
          release: lifecycle.release,
          checks: lifecycle.checks,
          lifecycle_fault: lifecycle.fault,
          engine: parse_resources(yaml["engine"]),
          runner_roles: @runner_role_parser.parse_all(yaml["runner_roles"]),
          coverage: @coverage_parser.parse(yaml[CoverageParser::KEY]),
        )
      end

      # The lifecycle half: `targets:`, then the channels, the release and
      # the checks parsed against them. A refusal anywhere in it is kept,
      # not raised — the verbs it implies carry it (LifecycleFault) — so a
      # dev.yml one grammar ahead of this dev still loads for every other
      # command.
      #
      # Every lifecycle parser (TargetDeclarationParser, ChannelParser,
      # ReleaseParser, CheckParser) and the vocabulary they build (Target,
      # TargetPattern, ReleaseTargets, Channel) refuses a declaration as an
      # ArgumentError, as CommandParser refuses a command; that one class is
      # what makes the deferral one rescue. The loader's own cross-rules are
      # RuntimeErrors and pass through: a channel, release or check shaped
      # for targets the project does not declare is a fact about this
      # dev.yml, not about this dev.
      #
      # @param raw_targets [Object, nil] the `targets` value as YAML delivered it
      # @param raw_commands [Hash] the `commands` mapping as YAML delivered it
      # @return [LifecycleSection]
      # @raise [ChannelWithoutTargetsError]
      # @raise [ReleaseWithoutTargetsError]
      # @raise [CheckWithoutTargetsError]
      # @raise [ChannelOutsideReleaseError]
      sig { params(raw_targets: T.untyped, raw_commands: T::Hash[T.untyped, T.untyped]).returns(LifecycleSection) }
      def parse_lifecycle(raw_targets, raw_commands)
        targets = @target_parser.parse_all(raw_targets)
        channels = parse_channels(raw_commands, targets)
        release = parse_release(raw_commands, targets)
        checks = parse_checks(raw_commands, targets)
        assert_channels_within_release!(channels, release)
        LifecycleSection.new(targets:, channels:, release:, checks:, fault: nil)
      rescue ArgumentError => e
        LifecycleSection.new(
          targets: {},
          channels: {},
          release: nil,
          checks: {},
          fault: LifecycleFault.new(refusal: e, verbs: derived_verbs(raw_commands)),
        )
      end

      # The verbs a declared `targets:` implies, readable or not: `build`,
      # `run` and `package` from the key itself, `deploy` and `release` from
      # the `commands:` entries that would have been lifted out as channels
      # and the release declaration, `test` and `style` from the entries
      # that would have been lifted out as checks.
      #
      # @param raw_commands [Hash] the `commands` mapping as YAML delivered it
      # @return [Array<String>]
      sig { params(raw_commands: T::Hash[T.untyped, T.untyped]).returns(T::Array[String]) }
      def derived_verbs(raw_commands)
        DERIVED_COMMANDS + lifted_commands(raw_commands)
      end

      # The `commands:` keys that leave the command tree once targets are
      # declared: `deploy` and `release` by name, `test` and `style` when
      # they carry `target:`.
      #
      # @param raw_commands [Hash] the `commands` mapping as YAML delivered it
      # @return [Array<String>] those present
      sig { params(raw_commands: T::Hash[T.untyped, T.untyped]).returns(T::Array[String]) }
      def lifted_commands(raw_commands)
        [ChannelParser::DEPLOY, ReleaseParser::RELEASE].select { |verb| raw_commands.key?(verb) } +
          @check_parser.declared_checks(raw_commands)
      end

      # With targets declared, a `commands: test:` or `commands: style:`
      # carrying `target:` is a check and leaves the command tree (the
      # caller drops the key); either without `target:` is a plain command.
      # Without targets, `target:` on them is the one shape that cannot
      # mean anything there.
      #
      # @param raw_commands [Hash] the `commands` mapping as YAML delivered it
      # @param targets [Hash{String => Lifecycle::TargetDeclaration}]
      # @return [Hash{String => Lifecycle::TargetPattern}] empty without targets
      # @raise [CheckWithoutTargetsError]
      sig do
        params(raw_commands: T::Hash[T.untyped, T.untyped], targets: T::Hash[String, Lifecycle::TargetDeclaration])
          .returns(T::Hash[String, Lifecycle::TargetPattern])
      end
      def parse_checks(raw_commands, targets)
        return @check_parser.parse_all(raw_commands, targets.values) if targets.any?

        declared = @check_parser.declared_checks(raw_commands)
        return {} if declared.empty?

        raise CheckWithoutTargetsError,
          "dev.yml declares `#{CheckParser::TARGET_KEY}:` on #{prose_list(declared.map { |verb| "`#{verb}`" })} but no " \
            "`targets:` — a check runs a target, so declare the target it names"
      end

      # `target:` is a check's key and only `test` and `style` are checks:
      # on any other command, at any depth, it is refused — a `run:` is how
      # a command says what it does. Scanned on the raw entries, before the
      # lifecycle half, so the refusal holds with or without `targets:`.
      #
      # @param raw_commands [Hash] the `commands` mapping as YAML delivered it
      # @return [void]
      # @raise [TargetOnCommandError]
      sig { params(raw_commands: T::Hash[T.untyped, T.untyped]).void }
      def reject_target_on_commands(raw_commands)
        offending = raw_command_paths(raw_commands).reject { |path| path.one? && CheckParser::CHECK_VERBS.include?(T.must(path.first)) }
        return if offending.empty?

        raise TargetOnCommandError,
          "dev.yml declares `#{CheckParser::TARGET_KEY}:` on #{offending.map { |path| "'#{path.join(" ")}'" }.join(", ")}, " \
            "but only #{prose_list(CheckParser::CHECK_VERBS.map { |verb| "`#{verb}`" })} run a target in a verb's place — " \
            "a command declares what it does under `run:`"
      end

      # Every command path whose raw entry carries `target:`, parents before
      # children, in declaration order.
      #
      # @param raw [Object] one level of the raw `commands:` mapping
      # @param prefix [Array<String>] the path to this level
      # @return [Array<Array<String>>]
      sig { params(raw: T.untyped, prefix: T::Array[String]).returns(T::Array[T::Array[String]]) }
      def raw_command_paths(raw, prefix = [])
        return [] unless raw.is_a?(Hash)

        raw.flat_map do |name, entry|
          next [] unless entry.is_a?(Hash)

          path = prefix + [name.to_s]
          own = entry.key?(CheckParser::TARGET_KEY) ? [path] : []
          own + raw_command_paths(entry["commands"], path)
        end
      end

      # With targets declared, `commands: deploy:` is the project's channels
      # and leaves the command tree (the caller drops the key). Without
      # targets, `deploy` stays a plain command — unless a child already
      # carries `targets:`, the one shape that cannot mean anything there.
      #
      # @param raw_commands [Hash] the `commands` mapping as YAML delivered it
      # @param targets [Hash{String => Lifecycle::TargetDeclaration}]
      # @return [Hash{String => Lifecycle::Channel}] empty without targets
      # @raise [ChannelWithoutTargetsError]
      sig { params(raw_commands: T::Hash[T.untyped, T.untyped], targets: T::Hash[String, Lifecycle::TargetDeclaration]).returns(T::Hash[String, Lifecycle::Channel]) }
      def parse_channels(raw_commands, targets)
        return @channel_parser.parse_all(raw_commands[ChannelParser::DEPLOY], targets.values) if targets.any?
        return {} unless @channel_parser.channels_declared?(raw_commands)

        raise ChannelWithoutTargetsError,
          "dev.yml declares a `deploy` channel (`#{ChannelParser::ACCEPTS_KEY}:` on a `deploy` child) but no `targets:` — " \
            "a channel accepts builds, so declare the targets they come from"
      end

      # A release is what `deploy --release` ships from, so every declared
      # channel's targets must be among the release's; a channel beside no
      # release ships from the store alone and has nothing to be within.
      #
      # @param channels [Hash{String => Lifecycle::Channel}]
      # @param release [Lifecycle::ReleaseTargets, nil]
      # @return [void]
      # @raise [ChannelOutsideReleaseError]
      sig { params(channels: T::Hash[String, Lifecycle::Channel], release: T.nilable(Lifecycle::ReleaseTargets)).void }
      def assert_channels_within_release!(channels, release)
        return if release.nil?

        channels.each_value do |channel|
          outside = channel.targets.reject { |target| release.targets.include?(target) }
          next if outside.empty?

          raise ChannelOutsideReleaseError,
            "channel 'deploy #{channel}' ships #{outside.map(&:name).join(", ")}, which the release does not carry " \
              "(release.targets: #{release.names.join(", ")}) — add it to `release: { targets: [...] }`, or ship what the release carries"
        end
      end

      # With targets declared, `commands: release:` is what a release contains
      # and leaves the command tree (the caller drops the key); absent, there
      # is no release and no `release` verb. Without targets, `release` stays
      # a plain command — unless it already carries `targets:`, the one shape
      # that cannot mean anything there.
      #
      # @param raw_commands [Hash] the `commands` mapping as YAML delivered it
      # @param targets [Hash{String => Lifecycle::TargetDeclaration}]
      # @return [Lifecycle::ReleaseTargets, nil] nil without targets or without
      #   a `release` entry
      # @raise [ReleaseWithoutTargetsError]
      sig { params(raw_commands: T::Hash[T.untyped, T.untyped], targets: T::Hash[String, Lifecycle::TargetDeclaration]).returns(T.nilable(Lifecycle::ReleaseTargets)) }
      def parse_release(raw_commands, targets)
        if targets.any?
          return nil unless raw_commands.key?(ReleaseParser::RELEASE)

          return @release_parser.parse(raw_commands[ReleaseParser::RELEASE], targets.values)
        end
        return nil unless @release_parser.release_declared?(raw_commands)

        raise ReleaseWithoutTargetsError,
          "dev.yml declares what a release contains (`#{ReleaseParser::TARGETS_KEY}:` on `release`) but no `targets:` — " \
            "a release packages builds, so declare the targets they come from"
      end

      # With targets declared, `build`, `run` and `package` exist as derived
      # verbs, so a project command of any of those names is refused with
      # what to declare instead. The rule needs only the key: it holds for
      # a `targets:` this dev could not read.
      #
      # @param commands [Hash{String => ProjectNode}] the top-level commands
      # @param targets_declared [Boolean] whether dev.yml declares `targets:`
      # @return [void]
      # @raise [DerivedCommandDeclaredError]
      sig { params(commands: T::Hash[String, ProjectNode], targets_declared: T::Boolean).void }
      def reject_derived_commands(commands, targets_declared:)
        return unless targets_declared

        declared = DERIVED_COMMANDS & commands.keys
        return if declared.empty?

        keys = prose_list(declared.map { |verb| "`commands: #{verb}:`" })
        raise DerivedCommandDeclaredError,
          "dev.yml declares #{keys} beside `targets:`, but #{prose_list(declared)} #{declared.one? ? "is" : "are"} " \
            "derived from `targets:` — declare what it ran on the target (`#{TargetDeclarationParser::BUILDER_KEY}:`, " \
            "`#{TargetDeclarationParser::RUN_KEY}:`, `#{TargetDeclarationParser::PACKAGER_KEY}:`) and delete the command"
      end

      # `a`, `a and b`, `a, b and c`.
      #
      # @param items [Array<String>]
      # @return [String]
      sig { params(items: T::Array[String]).returns(String) }
      def prose_list(items)
        return items.join(" and ") if items.size <= 2

        "#{T.must(items[0...-1]).join(", ")} and #{items.last}"
      end

      # With targets declared, no command at any depth may be named like a
      # build or a build pattern of them: the lifecycle verbs take the build
      # positionally, and a child of the same name would shadow it.
      #
      # @param commands [Hash{String => ProjectNode}] the top-level commands
      # @param targets [Hash{String => Lifecycle::TargetDeclaration}]
      # @return [void]
      # @raise [TargetNamedCommandError]
      sig { params(commands: T::Hash[String, ProjectNode], targets: T::Hash[String, Lifecycle::TargetDeclaration]).void }
      def reject_build_named_commands(commands, targets)
        return if targets.empty?

        build_names = targets.values.flat_map(&:pattern_names)
        offending = command_paths(commands).select { |path| build_names.include?(T.must(path.last)) }
        return if offending.empty?

        raise TargetNamedCommandError,
          "dev.yml names #{offending.one? ? "a command" : "commands"} like a target: " \
            "#{offending.map { |path| "'#{path.join(" ")}'" }.join(", ")} — the lifecycle verbs take a build " \
            "positionally (`dev build <target>`), so rename the command or the target"
      end

      # Every command path in the tree, parents before children, in
      # declaration order.
      #
      # @param commands [Hash{String => Command}] one level of the tree
      # @param prefix [Array<String>] the path to this level
      # @return [Array<Array<String>>]
      sig { params(commands: T::Hash[String, Command], prefix: T::Array[String]).returns(T::Array[T::Array[String]]) }
      def command_paths(commands, prefix = [])
        commands.flat_map do |name, node|
          path = prefix + [name]
          [path] + command_paths(node.children, path)
        end
      end

      # The retired keys are refused before any command exists: the
      # Dockerfile path's `build.container` block (each key it carries, with
      # where it went), every command's `container:` flag, every command's
      # `runs_on:` with its `environment:` replacement — nested commands
      # included — and every target's `build:` / `package:` with the port
      # key each became; in document order, one message.
      #
      # @param yaml [Hash]
      # @return [void]
      # @raise [RetiredKeysError]
      sig { params(yaml: T::Hash[String, T.untyped]).void }
      def reject_retired_keys(yaml)
        lines = []
        block = yaml.dig("build", "container")
        lines.concat(block_migrations(block)) if block.is_a?(Hash)
        lines.concat(command_key_migrations(["commands"], yaml["commands"]))
        lines.concat(target_port_key_migrations(yaml["targets"]))
        return if lines.empty?

        raise RetiredKeysError,
          "dev.yml carries retired keys — migrate each (the Dockerfile path is gone: " \
            "declare an `image` block in dependencies.rb; `#{RUNS_ON_KEY}:` is `#{ENVIRONMENT_KEY}:`; " \
            "a target's ports are `#{TargetDeclarationParser::BUILDER_KEY}:` and `#{TargetDeclarationParser::PACKAGER_KEY}:`):" \
            "\n  #{lines.join("\n  ")}"
      end

      # @param raw_targets [Object, nil] the `targets` value as YAML delivered it
      # @return [Array<String>] a migration line per retired port spelling
      #   on each target, the value unchanged; scanned on the raw entries,
      #   so the refusal names the key whether or not the block parses on
      #   this dev
      sig { params(raw_targets: T.untyped).returns(T::Array[String]) }
      def target_port_key_migrations(raw_targets)
        return [] unless raw_targets.is_a?(Hash)

        raw_targets.flat_map do |name, entry|
          next [] unless entry.is_a?(Hash)

          RETIRED_PORT_KEYS.filter_map do |retired_key, key|
            "targets.#{name}.#{retired_key} → #{key}" if entry.key?(retired_key)
          end
        end
      end

      # @param block [Hash] the `build.container` mapping
      # @return [Array<String>] a line per key the block carries; one for an empty block
      sig { params(block: T::Hash[T.untyped, T.untyped]).returns(T::Array[String]) }
      def block_migrations(block)
        lines = block.keys.map do |key|
          "build.container.#{key} → #{BLOCK_KEY_MIGRATIONS.fetch(key.to_s, GONE_WITH_THE_DOCKERFILE)}"
        end
        lines.empty? ? ["build.container → delete the block"] : lines
      end

      # @param path [Array<String>] the dev.yml path of this `commands:` mapping
      # @param raw [Object] its value as YAML delivered it
      # @return [Array<String>] a migration line per `container:` flag and
      #   per `runs_on:` under it, deepest last
      sig { params(path: T::Array[String], raw: T.untyped).returns(T::Array[String]) }
      def command_key_migrations(path, raw)
        return [] unless raw.is_a?(Hash)

        raw.flat_map do |name, entry|
          next [] unless entry.is_a?(Hash)

          entry_path = path + [name.to_s]
          own = []
          if entry.key?("container")
            value = entry["container"]
            went = if value == false
              "`#{ENVIRONMENT_KEY}: #{EnvironmentRef::HOST}`"
            else
              "delete it (the image's name under `#{ENVIRONMENT_KEY}:`, or nothing)"
            end
            own << "#{(entry_path + ["container"]).join(".")}: #{value.inspect} → #{went}"
          end
          if entry.key?(RUNS_ON_KEY)
            value = entry[RUNS_ON_KEY]
            # The value's domain is unchanged — an `image` block's name, or
            # `host` — so a well-formed value migrates verbatim.
            went = value.is_a?(String) ? "`#{ENVIRONMENT_KEY}: #{value}`" : "`#{ENVIRONMENT_KEY}: <image name> | #{EnvironmentRef::HOST}`"
            own << "#{(entry_path + [RUNS_ON_KEY]).join(".")}: #{value.inspect} → #{went}"
          end
          own + command_key_migrations(entry_path + ["commands"], entry["commands"])
        end
      end

      # `ruby:` is a removed dev.yml key — rejected at parse time with a
      # dependencies.rb migration message instead of silently ignoring it.
      #
      # @param yaml [Hash]
      # @return [void]
      # @raise [UnsupportedDevYamlRubyError]
      sig { params(yaml: T::Hash[String, T.untyped]).void }
      def reject_removed_ruby_key(yaml)
        ruby_version = yaml["ruby"]&.to_s
        return if ruby_version.nil? || ruby_version.empty?

        raise UnsupportedDevYamlRubyError,
          "dev.yml `ruby:` is no longer supported; declare the toolchain in dependencies.rb: " \
            'Dev::Deps.define { ruby "x.y.z" }'
      end

      # `runner:` is a retired dev.yml key — enrollment identity is a machine
      # fact, not a repo declaration: the repo label derives from the repo name
      # and everything else is flags (`dev runner register`). A warning, not an
      # error: the block simply means nothing now, and existing enrollments
      # keep working untouched.
      #
      # @param yaml [Hash]
      # @return [void]
      sig { params(yaml: T::Hash[String, T.untyped]).void }
      def warn_retired_runner_key(yaml)
        return unless yaml.key?("runner")

        $stderr.puts "dev: dev.yml `runner:` is retired and ignored — the repo runner label now derives " \
                     "from the repo name (`dev runner register`); delete the block."
      end

      # The engine floor, the top-level `engine:` block, coerced to integers
      # at the parse boundary; a missing or non-hash block is no hint at all.
      #
      # @param raw [Object, nil] the block as YAML gave it
      # @return [EngineResources::Hint, nil]
      sig { params(raw: T.untyped).returns(T.nilable(EngineResources::Hint)) }
      def parse_resources(raw)
        return nil unless raw.is_a?(Hash)

        cpus = raw["cpus"]
        memory_gib = raw["memory_gib"]
        disk_gib = raw["disk_gib"]
        EngineResources::Hint.new(
          cpus: cpus.nil? ? nil : Integer(cpus),
          memory_gib: memory_gib.nil? ? nil : Integer(memory_gib),
          disk_gib: disk_gib.nil? ? nil : Integer(disk_gib),
        )
      end
    end
  end
end
