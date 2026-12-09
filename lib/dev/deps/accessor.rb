# typed: strict
# frozen_string_literal: true

require "stringio"
require "dev/host_environment"
require_relative "dependency"
require_relative "dependency_target"
require_relative "environment"
require_relative "lockfile"
require_relative "package_id"
require_relative "artifact_store"
require_relative "ficsit_integration"
require_relative "xcode_integration"
require_relative "gh_integration"
require_relative "wwise_integration"
require_relative "steam_integration"
require_relative "egs_integration"

module Dev
  module Deps
    # Read-only accessor over the lockfile + artifact store, surfaced as
    # `dev deps path <target>`. It answers "where is a locked target's
    # artifact?" — the cached zip for a ficsit mod target, the DEVELOPER_DIR
    # for the pinned Xcode, the published tree of a gh release or a wwise
    # cache — so consumers (deploy, build scripts, CI) resolve paths from
    # the lockfile instead of reconstructing the store's layout.
    #
    # The operand is a target in dev's target grammar
    # (`<dependency>[-<role>][-<platform>]`), looked up across the lock's
    # pins under the one-value rule the lifecycle verbs follow: a name that
    # admits one target answers it; a partial name admitting several
    # (`SML` over `SML-win64`, `SML-server-win64`, `SML-server-linux64`) is
    # refused naming them. A dependency with one universal artifact (Xcode,
    # a gh source tree, a depot) has one target named by the dependency, so
    # `dev deps path UnrealEngineMac` reads as it always did. Two pins may
    # publish one target name (a gh row and a ficsit row both called `SML`):
    # the integration qualifies it then — `dev deps path ficsit SML-win64`
    # — and only then is the qualifier needed.
    #
    # A pin is installed where it is held (Dependency#held_in?), so an
    # artifact missing here is answered by where it is: a pin of other
    # environments alone lives in their data roots, and the refusal names
    # them and this environment rather than an install that would place
    # nothing.
    class Accessor
      extend T::Sig

      # All are the caller's problem, not dev's, so they descend from the
      # two roots Runner#exit_for prints as a clean `dev: …` line (exit 1):
      # a malformed invocation or an operand the lockfile does not know is
      # an ArgumentError; a locked target whose artifact is not provisioned
      # yet ("run dev up") is a RuntimeError.
      class UsageError < RuntimeError; end
      class NotLockedError < ArgumentError; end
      class TargetNotLockedError < ArgumentError; end
      class AmbiguousTargetError < ArgumentError; end
      class NotCachedError < RuntimeError; end
      class NotInstalledError < RuntimeError; end

      USAGE = "usage: dev deps path <target> | dev deps path <integration> <target>"

      # The integrations whose pins place something `dev deps path` can
      # answer: the tree integrations by the class whose placement rule
      # names the tree, and the two whose artifact is not a store tree.
      TREE_INTEGRATIONS = T.let(
        { gh: GhIntegration, steam: SteamIntegration, egs: EgsIntegration, wwise: WwiseIntegration }.freeze,
        T::Hash[Symbol, T.class_of(Integration)],
      )
      INTEGRATIONS = T.let([:ficsit, :xcode, *TREE_INTEGRATIONS.keys].freeze, T::Array[Symbol])

      # The one-release alias of `dev deps path <target>` for a ficsit mod:
      # `dev deps path ficsit <mod> <target>`, the target in dev's grammar
      # or in ficsit.app's spelling (`LinuxServer`), as snappy's scripts
      # wrote it before dev#845. Delete with the next release (dev#852).
      ALIAS_INTEGRATION = "ficsit"

      # A target one of the lock's pins publishes: what a `dev deps path`
      # operand resolves to, and what the refusals list.
      class LockedTarget < T::Struct
        extend T::Sig

        const :pin, Dependency
        const :target, DependencyTarget

        # @return [String] the target's name, in dev's grammar
        sig { returns(String) }
        def name
          target.name
        end

        # Whether an operand names this target, fully or as a partial name
        # that stops on a segment boundary before it (`SML`, `SML-server`
        # for `SML-server-linux64`).
        #
        # @param operand [String]
        # @return [Boolean]
        sig { params(operand: String).returns(T::Boolean) }
        def admitted_by?(operand)
          name == operand || name.start_with?("#{operand}#{DependencyTarget::SEPARATOR}")
        end

        # @return [String] the target as a refusal names it when the
        #   integration must be said: `ficsit SML-win64`
        sig { returns(String) }
        def qualified_name
          "#{pin.integration} #{name}"
        end
      end

      # @param lockfile [Lockfile] the project's lock
      # @param store [ArtifactStore] where published trees and cached blobs live
      # @param xcode_install_root [String] where Xcode bundles live (tests use a tmpdir)
      # @param host [String] this build host's OS ("darwin" / "linux"): a tree
      #   locked to another host is in that host's data root, never this one
      # @param environment [Environment] the environment this lookup runs in
      #   — the image this machine was provisioned from, else its OS's host:
      #   a pin held in other environments alone is in their data roots
      sig do
        params(
          lockfile: Lockfile, store: ArtifactStore, xcode_install_root: String, host: String, environment: Environment,
        ).void
      end
      def initialize(lockfile:, store:, xcode_install_root: XcodeIntegration::INSTALL_ROOT, host: Deps.detect_host,
                     environment: Environment.current(image: HostEnvironment.new.name, host_os: host))
        @lockfile = lockfile
        @store = store
        @xcode_install_root = xcode_install_root
        @host = host
        @environment = environment
      end

      # Print the artifact path a `dev deps path …` invocation asks for.
      #
      # The path is the one line on `out`: scripts read it as
      # `$(dev deps path …)`, so anything else dev has to say — the alias's
      # deprecation — goes to `err`, never beside it.
      #
      # @param args [Array<String>] argv after `deps path`: a target, an
      #   integration then a target, or the alias `ficsit <mod> <target>`
      # @param out [IO, StringIO] where the path goes
      # @param err [IO, StringIO] where a deprecation note goes
      # @raise [UsageError] on an invocation of none of the three shapes
      sig { params(args: T::Array[String], out: T.any(IO, StringIO), err: T.any(IO, StringIO)).void }
      def print_path(args, out: $stdout, err: $stderr)
        first, second, third = args
        resolved = case args.size
        when 1 then path(T.must(first))
        when 2 then path(T.must(second), integration: integration_named(T.must(first)))
        when 3 then alias_path(T.must(first), T.must(second), T.must(third), err:)
        else raise UsageError, USAGE
        end
        out.puts(resolved.to_s)
      end

      # Resolve the artifact path of one locked target.
      #
      # @param operand [String] the target's name in dev's grammar, or a
      #   partial name that leaves one target
      # @param integration [Symbol, nil] the integration whose pins to look
      #   among, when two pins publish the name
      # @return [Pathname] absolute path to the artifact
      # @raise [TargetNotLockedError] if no locked target has the name
      # @raise [AmbiguousTargetError] if several do
      # @raise [NotCachedError] if a ficsit zip isn't in the cache (run dev up)
      # @raise [NotInstalledError] if the pinned Xcode or a tree isn't installed (run dev up)
      sig { params(operand: String, integration: T.nilable(Symbol)).returns(Pathname) }
      def path(operand, integration: nil)
        locked = integration ? locked_targets.select { |candidate| candidate.pin.integration == integration } : locked_targets
        admitted = locked.select { |candidate| candidate.admitted_by?(operand) }
        if admitted.empty?
          raise TargetNotLockedError,
            "'#{operand}' names no locked target (locked: #{locked.map(&:name).join(", ")}) — run dev deps update"
        end
        return artifact_path(T.must(admitted.first)) if admitted.one?

        raise AmbiguousTargetError, "'#{operand}' admits #{admitted.size} targets: #{listing(admitted)} — name one"
      end

      private

      # @param word [String] the first of two operands
      # @return [Symbol] the integration it names
      # @raise [UsageError] when it names none `dev deps path` answers
      sig { params(word: String).returns(Symbol) }
      def integration_named(word)
        integration = word.to_sym
        return integration if INTEGRATIONS.include?(integration)

        raise UsageError, "#{USAGE} (integrations: #{INTEGRATIONS.join(", ")})"
      end

      # The alias form, `dev deps path ficsit <mod> <target>`, with the
      # target in either spelling: the same zip `dev deps path <target>`
      # answers, and a note naming that form.
      #
      # @param integration [String] the first operand, which the alias requires to be `ficsit`
      # @param mod [String] the mod's name, as its pin is named
      # @param operand [String] the target as the caller spelled it
      # @param err [IO, StringIO] where the deprecation note goes
      # @return [Pathname]
      # @raise [UsageError] if the first operand is not `ficsit`
      # @raise [NotLockedError] if the mod isn't in the lockfile
      # @raise [TargetNotLockedError] if the operand names none of its locked targets
      sig { params(integration: String, mod: String, operand: String, err: T.any(IO, StringIO)).returns(Pathname) }
      def alias_path(integration, mod, operand, err:)
        raise UsageError, USAGE unless integration == ALIAS_INTEGRATION

        pin = @lockfile.pin(PackageId.new(integration: ALIAS_INTEGRATION.to_sym, name: mod))
        raise NotLockedError, "#{mod} (#{ALIAS_INTEGRATION}) is not in the lockfile — run dev deps update" unless pin

        target = ficsit_target(pin, operand).dependency_target(pin.name)
        err.puts(
          "deprecated: `dev deps path #{ALIAS_INTEGRATION} #{mod} #{operand}` — a target is named on its own: " \
            "`dev deps path #{target}`; the alias goes with the next release",
        )
        ficsit_blob(pin, target)
      end

      # The locked ficsit target an alias operand names, in either spelling.
      #
      # @param pin [Dependency] a locked ficsit mod
      # @param operand [String] the target in dev's grammar or ficsit.app's
      # @return [FicsitTarget]
      # @raise [TargetNotLockedError]
      sig { params(pin: Dependency, operand: String).returns(FicsitTarget) }
      def ficsit_target(pin, operand)
        targets = FicsitIntegration.locked_targets(pin).keys
        targets.find { |candidate| [candidate.dependency_target(pin.name).name, candidate.to_s].include?(operand) } ||
          raise(TargetNotLockedError,
            "#{pin.name} has no locked #{operand} target (locked: #{targets.map { |candidate| candidate.dependency_target(pin.name) }.join(", ")})")
      end

      # Every target the lock's answerable pins publish, in lock order.
      #
      # @return [Array<LockedTarget>]
      sig { returns(T::Array[LockedTarget]) }
      def locked_targets
        @lockfile.pins.select { |pin| INTEGRATIONS.include?(pin.integration) }.flat_map do |pin|
          targets_of(pin).map { |target| LockedTarget.new(pin:, target:) }
        end
      end

      # The targets a pin publishes: its `targets:` block's keys, read
      # through the ficsit integration for a ficsit mod (whose block a lock
      # written before dev#837 keys by ficsit.app's names), else the one
      # target named by the dependency — a universal artifact.
      #
      # @param pin [Dependency]
      # @return [Array<DependencyTarget>]
      sig { params(pin: Dependency).returns(T::Array[DependencyTarget]) }
      def targets_of(pin)
        return FicsitIntegration.locked_targets(pin).keys.map { |target| target.dependency_target(pin.name) } if pin.integration == :ficsit

        block = pin.metadata[Dependency::TARGETS]
        return [DependencyTarget.new(dependency: pin.name)] unless block

        block.keys.map { |name| DependencyTarget.parse(name, dependency: pin.name) }
      end

      # The admitted targets as a refusal lists them: each by name, qualified
      # by its integration when the set spans more than one — the qualifier
      # is the operand that picks between them.
      #
      # @param admitted [Array<LockedTarget>]
      # @return [String]
      sig { params(admitted: T::Array[LockedTarget]).returns(String) }
      def listing(admitted)
        spans_integrations = admitted.map { |candidate| candidate.pin.integration }.uniq.size > 1
        admitted.map { |candidate| spans_integrations ? candidate.qualified_name : candidate.name }.join(", ")
      end

      # @param locked [LockedTarget]
      # @return [Pathname]
      sig { params(locked: LockedTarget).returns(Pathname) }
      def artifact_path(locked)
        case locked.pin.integration
        when :ficsit then ficsit_blob(locked.pin, locked.target)
        when :xcode then xcode_developer_dir(locked.pin)
        else published_tree(locked.pin, placed_by: TREE_INTEGRATIONS.fetch(locked.pin.integration))
        end
      end

      # The published tree of a locked tree dep — the immutable directory its
      # integration publishes to the store at the place its identity names
      # (a gh release's tree, a steam depot, a wwise cache). Resolved from the
      # lock so a checkout always gets the version its lockfile names, not
      # whatever this machine installed last.
      #
      # @param pin [Dependency]
      # @param placed_by [Class<Integration>] the integration whose placement rule names the tree
      # @return [Pathname]
      # @raise [NotInstalledError]
      sig { params(pin: Dependency, placed_by: T.class_of(Integration)).returns(Pathname) }
      def published_tree(pin, placed_by:)
        key = placed_by.tree_key(pin)
        tree = @store.tree(key)
        return tree if tree

        # An install places a pin only where it is held, so no `dev up`
        # here would bring a pin of other environments — the build scripts
        # that need the path ask from inside one of them.
        raise NotInstalledError, held_elsewhere_message(pin) if held_elsewhere?(pin)

        # The retired `host:` stamp, read one release: each build host owns
        # the data root for its platform — a Mac never holds the linux
        # engine, its container does.
        locked_host = pin.metadata["host"]
        if locked_host && locked_host != @host
          raise NotInstalledError, "#{pin.name}@#{pin.version} is locked to #{locked_host} hosts: it lives in the " \
            "#{locked_host} build host's data root (the build container, on a #{@host} machine), not this one — " \
            "ask for it from inside, in a container: command"
        end

        raise NotInstalledError, "#{pin.name}@#{pin.version} is not installed at #{@store.tree_path(key)} — run dev up"
      end

      # The cached zip of one of a ficsit mod's locked targets.
      #
      # @param pin [Dependency] a locked ficsit mod
      # @param target [DependencyTarget] one of its locked targets
      # @return [Pathname]
      # @raise [NotCachedError]
      sig { params(pin: Dependency, target: DependencyTarget).returns(Pathname) }
      def ficsit_blob(pin, target)
        ficsit_target = FicsitTarget.of_dependency_target(target)
        facts = FicsitIntegration.locked_targets(pin).fetch(ficsit_target)
        key = FicsitIntegration.cache_key(name: pin.name, version: pin.version, target: ficsit_target, hash: facts["hash"])
        @store.blob(key) || raise(NotCachedError, not_cached_message(pin, target))
      end

      # The install fetches a locked target where its platform executes or
      # where a dev.yml target builds for it (DependencyTargetSelection), so
      # a missing zip names the install that fetches it — unless the pin
      # is held in other environments alone, where no install here
      # fetches anything. Every SMR target is built for a platform
      # (FicsitTarget), so the target has one.
      #
      # @param pin [Dependency] the locked mod
      # @param target [DependencyTarget] the target asked for
      # @return [String]
      sig { params(pin: Dependency, target: DependencyTarget).returns(String) }
      def not_cached_message(pin, target)
        return "#{pin.name} (#{target}) is not cached — #{held_elsewhere_message(pin)}" if held_elsewhere?(pin)

        platform = T.must(target.platform)
        "#{pin.name} (#{target}) is not cached — dev up downloads it where #{platform} executes, " \
          "or for a target that builds for #{platform}: dev up --target <target>"
      end

      # Whether the pin is held in environments this lookup's is not among
      # (Dependency#held_in?): its artifact is in their data roots, and no
      # install here places it.
      #
      # @param pin [Dependency]
      # @return [Boolean]
      sig { params(pin: Dependency).returns(T::Boolean) }
      def held_elsewhere?(pin)
        !pin.held_in?(@environment)
      end

      # Where a pin held elsewhere lives, and how to reach it: from inside
      # one of its environments — a command `dev.yml` places there.
      #
      # @param pin [Dependency] a pin #held_elsewhere?
      # @return [String]
      sig { params(pin: Dependency).returns(String) }
      def held_elsewhere_message(pin)
        holders = pin.environments.map { |environment| "`#{environment}`'s" }.join(" or ")
        "#{pin.name}@#{pin.version} lives in #{holders} data root, not `#{@environment}`'s — " \
          "ask for it from inside: a command placed there"
      end

      # The DEVELOPER_DIR of the locked Xcode pin — what build scripts export
      # so xcodebuild rides the pin (e.g. unreal-engine's Mac release job).
      #
      # @param pin [Dependency] the xcode pin
      # @return [Pathname]
      # @raise [NotInstalledError]
      sig { params(pin: Dependency).returns(Pathname) }
      def xcode_developer_dir(pin)
        developer_dir = Pathname(XcodeIntegration.developer_dir(pin.version, root: @xcode_install_root))
        unless developer_dir.directory?
          raise NotInstalledError,
            "xcode #{pin.version} is not installed at " \
            "#{XcodeIntegration.app_path(pin.version, root: @xcode_install_root)} — run dev up"
        end

        developer_dir
      end
    end
  end
end
