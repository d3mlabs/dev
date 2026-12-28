# typed: strict
# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "pathname"
require_relative "cd/hook_installer"
require_relative "deps/gem_skills"
require_relative "deps/local_store"
require_relative "deps/lockfile_store"
require_relative "deps/package_skills"
require_relative "learnings/synchronizer"
require_relative "provisioning_guard"
require_relative "runner_user"
require_relative "settings"
require_relative "shell_rc_hook"
require_relative "skills/corpus_channel"
require_relative "skills/legacy"
require_relative "skills/materializer"

module Dev
  # What keeping a host converged consists of — one method per piece of
  # machine state dev owns: the brew tooling layer, the shell RC hook, the
  # skill links (dev's own and the project's gem set), and the org
  # learnings artifacts. Every
  # operation shares the same contract: no user arguments, idempotent, and
  # warn-only (host hygiene rides other commands and must never block
  # them). Commands compose these verbs — `dev up`'s host half is
  # converge_tooling + install_rc_hook; `dev plan` and `dev deps install`
  # refresh the cheap artifact pair on every invocation.
  #
  # Anything host-scoped but not convergence-shaped (a user-facing verb
  # with arguments, a reporting surface) is not this class's business —
  # it belongs to its own command accessor.
  class HostService
    extend T::Sig

    PackageSkillsFactory = T.type_alias { T.proc.params(project_root: Pathname).returns(T::Array[Dev::Skills::Channel]) }

    # A canonical brew formula token: bare name or fully tap-qualified
    # user/repo/name (exactly one or three segments — a two-segment form is
    # not a formula reference), lowercase throughout (brew stores taps
    # downcased, so the canonical spelling is the lowercase one). The
    # deployment_formula value crosses a settings boundary into a brew
    # invocation, so validate its shape — a leading `-` must never reach
    # brew as a flag.
    FORMULA_PATTERN = T.let(
      %r{\A[a-z0-9][a-z0-9_.+@-]*(?:/[a-z0-9][a-z0-9_.+@-]*/[a-z0-9][a-z0-9_.+@-]*)?\z},
      Regexp,
    )

    # The generic tool's own formula — the self-update target for tapless
    # individuals who installed dev-core directly (no deployment).
    CORE_FORMULA = "dev-core"

    # The deployment formula's payload into the prefix's etc/dev/, by
    # file name: the system config and the org Brewfile.
    DEPLOYMENT_PAYLOAD = T.let(%w[config.yml Brewfile].freeze, T::Array[String])

    # brew's suffix for the fresh copy of an etc file it would not
    # overwrite on upgrade.
    BREW_KEPT_SUFFIX = ".default"

    # Answers whether this process may write the brew prefix.
    PrefixWritable = T.type_alias { T.proc.returns(T::Boolean) }

    # Answers who owns the brew prefix (nil without one, or unreadable).
    PrefixOwner = T.type_alias { T.proc.returns(T.nilable(String)) }

    # What #converge_tooling did with the brew tooling layer — the fact the
    # one summary that reports the host layer (the projectless `dev up`)
    # reads. Skipped means the prefix is another user's, who alone writes
    # it: `prefix_owner` names them (nil when the owner cannot be read). A
    # brewless machine's empty layer is converged: nothing was left undone.
    class ToolingOutcome < T::Struct
      const :skipped, T::Boolean
      const :prefix_owner, T.nilable(String)
    end

    # The layer converged, or had nothing to converge.
    TOOLING_CONVERGED = ToolingOutcome.new(skipped: false, prefix_owner: nil)

    class << self
      extend T::Sig

      # brew is single-owner: it refuses to write a prefix its caller does
      # not own, and on a Linux build host the prefix is the runner user's
      # by rule, so the operator's `dev up` there must not try.
      # brew's own test is the Cellar's writability; before a first install
      # there is no Cellar and the prefix itself answers. No prefix, or one
      # that is not there: not writable.
      #
      # @param prefix [String, nil] the brew prefix
      # @return [Boolean]
      sig { params(prefix: T.nilable(String)).returns(T::Boolean) }
      def prefix_writable?(prefix)
        return false unless prefix && File.directory?(prefix)

        cellar = File.join(prefix, "Cellar")
        File.writable?(File.directory?(cellar) ? cellar : prefix) ? true : false
      end

      # The probe for the machine's own prefix (Settings.brew_prefix).
      #
      # @return [Proc]
      sig { returns(PrefixWritable) }
      def default_prefix_writable
        -> { prefix_writable?(Dev::Settings.brew_prefix) }
      end

      # Who owns the machine's own prefix (Settings.brew_prefix, the one
      # prefix resolution) — the name a skipped layer is reported under.
      #
      # @return [Proc]
      sig { returns(PrefixOwner) }
      def default_prefix_owner
        lambda do
          prefix = Dev::Settings.brew_prefix
          prefix && RunnerUser.owner_of(prefix)
        end
      end

      # The package skills channels of a project, from its lock: the gem set
      # (bundler's roots), then one channel per tree integration the lock
      # pins, over the trees this store holds (dev#1026).
      #
      # @param project_root [Pathname, String]
      # @param store [Dev::Deps::ArtifactStore] where tree integrations publish
      # @return [Array<Dev::Skills::Channel>]
      sig { params(project_root: T.any(Pathname, String), store: Dev::Deps::ArtifactStore).returns(T::Array[Dev::Skills::Channel]) }
      def default_package_skills(project_root, store: Dev::Deps::LocalStore.new)
        lockfile = Dev::Deps::LockfileStore.new(dir: project_root).read
        [
          Dev::Deps::GemSkills.new(project_root: project_root),
          *Dev::Deps::PackageSkills.tree_channels(project_root: project_root, lockfile: lockfile, store: store),
        ]
      end
    end

    # Runs brew commands. Split by what the caller needs: `run` streams
    # output to the terminal (installs the user should see), `quiet?` only
    # answers success (existence checks).
    class BrewExecutor
      extend T::Sig

      # The boundary a test should have replaced when the guard fires.
      STUB_HINT = "HostService.new(brew_executor: …) with a recording executor"

      # A brew mutation (`update`, `upgrade`, `reinstall`, `bundle install`):
      # a provisioning seam, so the kill-switch gates it like `brew install`.
      #
      # @param cmd [Array<String>] argv, never a shell string
      # @return [Boolean]
      # @raise [ProvisioningGuard::ForbiddenError] while the test harness arms the guard
      sig { params(cmd: String).returns(T::Boolean) }
      def run(*cmd)
        ProvisioningGuard.check!("run #{cmd.join(" ")}", stub_hint: STUB_HINT)
        !!T.unsafe(Kernel).system(*cmd)
      end

      # @param cmd [Array<String>] argv, never a shell string
      # @return [Boolean]
      sig { params(cmd: String).returns(T::Boolean) }
      def quiet?(*cmd)
        _out, _err, status = T.unsafe(Open3).capture3(*cmd)
        status.success?
      rescue SystemCallError
        false
      end

      # @param cmd [Array<String>] argv, never a shell string
      # @return [String, nil] stdout on success; nil when the command fails or cannot run
      sig { params(cmd: String).returns(T.nilable(String)) }
      def capture(*cmd)
        out, _err, status = T.unsafe(Open3).capture3(*cmd)
        status.success? ? out : nil
      rescue SystemCallError
        nil
      end
    end

    # @param settings [Dev::Settings] source of deployment_formula and the
    #   system config location (whose directory also holds the Brewfile)
    # @param brew_executor [#run, #quiet?] brew invocation seam, injectable
    #   so tests never call brew
    # @param hook_installer [Dev::Cd::HookInstaller] the shell RC hook seam
    # @param materializer [Dev::Skills::Materializer] places skill channels
    # @param own_skills [Dev::Skills::OwnSkills] dev's shipped skills channel
    #   (defaults to the user-global root; override for tests)
    # @param package_skills_factory [Proc] builds a project's package skills
    #   channels — the gem set, then one per tree integration its lock pins
    #   (.default_package_skills; injectable so tests never spawn bundler)
    # @param synchronizer [Dev::Learnings::Synchronizer, Dev::Learnings::UnconfiguredSynchronizer]
    #   the org learnings read path (the unconfigured null object when no
    #   knowledge repo is set)
    # @param prefix_writable [Proc] whether this process may write the brew
    #   prefix (HostService.prefix_writable? on the machine's; injectable
    #   so tests never read the machine)
    # @param prefix_owner [Proc] who owns the brew prefix — named when the
    #   layer is skipped for them (HostService.default_prefix_owner on the
    #   machine's; injectable so tests never read the machine)
    sig do
      params(
        settings: Dev::Settings,
        brew_executor: T.untyped,
        hook_installer: Dev::Cd::HookInstaller,
        materializer: Dev::Skills::Materializer,
        own_skills: Dev::Skills::OwnSkills,
        package_skills_factory: PackageSkillsFactory,
        synchronizer: T.untyped,
        prefix_writable: PrefixWritable,
        prefix_owner: PrefixOwner,
      ).void
    end
    def initialize(settings: Dev::Settings.new, brew_executor: BrewExecutor.new,
                   hook_installer: Dev::Cd::HookInstaller.new,
                   materializer: Dev::Skills::Materializer.new,
                   own_skills: Dev::Skills::OwnSkills.new,
                   package_skills_factory: ->(project_root) { HostService.default_package_skills(project_root) },
                   synchronizer: Dev::Learnings::Synchronizer.for(settings: settings, materializer: materializer),
                   prefix_writable: HostService.default_prefix_writable,
                   prefix_owner: HostService.default_prefix_owner)
      @settings = settings
      @brew_executor = brew_executor
      @hook_installer = hook_installer
      @materializer = materializer
      @own_skills = own_skills
      @package_skills_factory = package_skills_factory
      @synchronizer = synchronizer
      @prefix_writable = prefix_writable
      @prefix_owner = prefix_owner
    end

    # The brew tooling layer: brew converges brew — dev never
    # re-implements host tooling convergence, it only *triggers* brew's,
    # the same way it triggers bundler for gems. In order: deployment
    # sanity warning, `brew update` (so a deployment fix propagates on the
    # very next `dev up`), a scoped `brew upgrade` of the org's
    # self-named deployment formula (whose revision delivers dev itself
    # plus the org's config.yml and Brewfile into the prefix's etc/dev/),
    # then `brew bundle install` against the etc/dev/Brewfile when one
    # exists — the org's tooling list beyond the tool's own dependencies.
    #
    # dev owns no throttle: measured no-op costs are sub-second per step
    # (update ~0.5s, scoped upgrade ~0.4s, bundle ~0.9s), and brew's own
    # HOMEBREW_AUTO_UPDATE_SECS remains the only network rate limiter —
    # tunable through brew, not dev. The Brewfile presence is convention,
    # not configuration: no file (tapless individual, CI) means the step
    # self-skips. A no-op on brewless machines (no prefix means no system
    # config location, no Brewfile, nothing to upgrade), and — silently —
    # for a caller who does not own the prefix: on a Linux build host brew
    # is the runner user's, and this layer is *host* state the jobs
    # converge on their next run, so the operator's own `dev up` there
    # has nothing to converge and nothing to warn about. The checkout's
    # pins are not this layer: they are project state the operator's `dev
    # up` is for, and Dev::Deps::BrewIntegration escalates them to the
    # prefix owner with the operator's password.
    #
    # What happened is returned rather than printed: in a checkout the skip
    # stays silent (every `dev up` there would nag), while the projectless
    # bootstrap sums the host layer up and that summary has to be true —
    # the operator who ran it to upgrade dev must not read success over a
    # self-update that never ran.
    #
    # @return [ToolingOutcome] converged, or skipped for the prefix's owner
    sig { returns(ToolingOutcome) }
    def converge_tooling
      return TOOLING_CONVERGED unless system_config_path
      return ToolingOutcome.new(skipped: true, prefix_owner: @prefix_owner.call) unless @prefix_writable.call

      warn_unnamed_deployment
      self_update
      adopt_deployment_payload
      converge_brewfile if brewfile_path.file?
      TOOLING_CONVERGED
    end

    # Ensure the `dev cd` wrapper function + completer are in the user's
    # shell RC (idempotent) — provisioning is where dev's RC hooks land,
    # next to the shadowenv one. An unsupported shell is warned about, not
    # raised: `dev cd` is a convenience the rest of `dev up` does not need.
    #
    # @return [void]
    sig { void }
    def install_rc_hook
      @hook_installer.ensure_installed
    rescue Dev::ShellRcHook::UnsupportedShellError => e
      $stderr.puts "dev: warning: the dev cd shell hook was not installed — #{e.message}."
    end

    # Materialize the skill channels the host hooks own: dev's own shipped
    # set (user-global) and, given a project, its locked gem set
    # (project-scoped). Cheap and idempotent, so every hook point can afford
    # it — and `brew upgrade` refreshes shipped skills automatically (the
    # symlinks resolve through the installed tree, wherever brew put it).
    # The org channel is the learnings sync's to materialize, right after it
    # refreshes the cache (see sync_learnings). In a project, flat gem
    # links from the older layout are swept first.
    #
    # @param project_root [Pathname, String, nil] project whose package skills
    #   to materialize; nil skips them (no project context)
    # @return [void]
    sig { params(project_root: T.nilable(T.any(Pathname, String))).void }
    def sync_skills(project_root: nil)
      Dev::Skills::Legacy.sweep(project_root) if project_root
      @materializer.sync(hook_channels(project_root))
    end

    # Every skills channel dev materializes on this machine, for a project:
    # dev's own, the org tier (when a knowledge repo is configured), the
    # project's package channels (when in a project). What `dev skills`
    # reports and re-materializes.
    #
    # @param project_root [Pathname, String, nil]
    # @return [Array<Dev::Skills::Channel>]
    sig { params(project_root: T.nilable(T.any(Pathname, String))).returns(T::Array[Dev::Skills::Channel]) }
    def skill_channels(project_root: nil)
      own, *packages = hook_channels(project_root)
      [T.must(own), @synchronizer.org_channel, *packages].compact
    end

    # Refresh the machine's org learnings artifacts, best-effort (the
    # network pull bounded by a short timeout, never raising). The blocking
    # error-bubbling variant stays `dev learnings sync`'s own business.
    #
    # @param project_root [Pathname, String, nil] project to link the
    #   invariants render into; nil skips the link (no project context)
    # @return [void]
    sig { params(project_root: T.nilable(T.any(Pathname, String))).void }
    def sync_learnings(project_root: nil)
      @synchronizer.sync(project_root: project_root)
    end

    private

    # @param project_root [Pathname, String, nil]
    # @return [Array<Dev::Skills::Channel>] own + (the package channels when in a project)
    sig { params(project_root: T.nilable(T.any(Pathname, String))).returns(T::Array[Dev::Skills::Channel]) }
    def hook_channels(project_root)
      channels = T.let([@own_skills], T::Array[Dev::Skills::Channel])
      channels.concat(@package_skills_factory.call(Pathname(project_root))) if project_root
      channels
    end

    # An etc config.yml is evidence of a deployment, and a deployment must
    # name itself or org updates silently stop flowing (self-update has no
    # target). Resolved-value check: a user-file or ENV override counts as
    # named. Hand-rollers with only a Brewfile in etc never see this.
    #
    # @return [void]
    sig { void }
    def warn_unnamed_deployment
      return unless File.exist?(system_config_path.to_s)
      return if @settings.deployment_formula

      $stderr.puts "dev: warning: a deployment config exists at #{system_config_path} but no " \
        "deployment_formula is set — dev cannot self-update. Fix with: " \
        "`dev config set deployment_formula <org>/<tap>/<formula>`."
    end

    # `brew update` then a scoped upgrade of exactly one formula — never a
    # blanket `brew upgrade`; the user's unrelated packages are not dev's
    # business. The host follows the formula both ways: when the tap has
    # been pointed at an earlier release than the linked keg (`dev deploy
    # brew --release <previous>`, the rollback), `brew upgrade` would
    # leave the host where it is, so the formula — and the same-tap
    # dependencies it carries, which brew's unversioned `depends_on`
    # would otherwise leave at the newer keg — is reinstalled at the
    # tap's version instead.
    #
    # @return [void]
    sig { void }
    def self_update
      unless @brew_executor.run("brew", "update", "--quiet")
        $stderr.puts "dev: warning: brew update failed — skipping the dev self-update check."
        return
      end

      target = upgrade_target
      return unless target

      past = past_the_tap(target)
      if past.empty?
        $stderr.puts "dev: warning: brew upgrade #{target} failed." unless @brew_executor.run("brew", "upgrade", "--quiet", target)
      elsif !@brew_executor.run("brew", "reinstall", "--quiet", *past)
        $stderr.puts "dev: warning: brew reinstall #{past.join(" ")} failed."
      end
    end

    # The formulas among the target and its same-tap dependencies whose
    # linked keg is newer than the version the tap now carries, the
    # dependencies first (brew installs a formula over its dependencies
    # as they stand). Empty when every keg is level with or behind its
    # formula — the upgrade's business — and when brew cannot report the
    # formula at all.
    #
    # @param target [String] the formula, as `upgrade_target` names it
    # @return [Array<String>] full names, in reinstall order
    sig { params(target: String).returns(T::Array[String]) }
    def past_the_tap(target)
      main = formula_facts([target]).first
      return [] if main.nil?

      tap = main["tap"].to_s
      same_tap = Array(main["dependencies"]).grep(String).select { |name| name.start_with?("#{tap}/") }
      dependencies = same_tap.empty? ? [] : formula_facts(same_tap)
      (dependencies + [main]).select { |facts| keg_newer?(facts) }.map { |facts| facts.fetch("full_name").to_s }
    end

    # `brew info --json=v2` for the named formulas: one hash per formula,
    # in brew's order. Empty when brew fails or answers no JSON.
    #
    # @param names [Array<String>]
    # @return [Array<Hash>]
    sig { params(names: T::Array[String]).returns(T::Array[T::Hash[String, T.untyped]]) }
    def formula_facts(names)
      out = @brew_executor.capture("brew", "info", "--json=v2", *names)
      return [] if out.nil?

      Array(JSON.parse(out)["formulae"]).grep(Hash)
    rescue JSON::ParserError
      []
    end

    # @param facts [Hash] one formula's `brew info` facts
    # @return [Boolean] whether its linked keg is a newer version than the formula's stable one
    sig { params(facts: T::Hash[String, T.untyped]).returns(T::Boolean) }
    def keg_newer?(facts)
      linked = facts["linked_keg"]
      stable = facts.dig("versions", "stable")
      return false unless linked.is_a?(String) && stable.is_a?(String)

      Gem::Version.correct?(linked) && Gem::Version.correct?(stable) && Gem::Version.new(linked) > Gem::Version.new(stable)
    end

    # The one formula the self-update may touch: the org's self-named
    # deployment, or dev-core for tapless individuals, or nothing (source
    # checkouts).
    #
    # @return [String, nil]
    sig { returns(T.nilable(String)) }
    def upgrade_target
      formula = @settings.deployment_formula
      if formula
        return formula if FORMULA_PATTERN.match?(formula)

        $stderr.puts "dev: warning: ignoring malformed deployment_formula #{formula.inspect}."
        return nil
      end

      CORE_FORMULA if @brew_executor.quiet?("brew", "list", "--formula", "--versions", CORE_FORMULA)
    end

    # The org tooling list, converged by brew's own mechanism. brew bundle
    # upgrades outdated entries by default, so org tools stay current.
    #
    # @return [void]
    sig { void }
    def converge_brewfile
      return if @brew_executor.run("brew", "bundle", "install", "--file=#{brewfile_path}")

      $stderr.puts "dev: warning: brew bundle failed for #{brewfile_path} — host tooling may be incomplete."
    end

    # brew protects etc/: a payload file already on the host survives the
    # deployment's upgrade and the fresh copy lands beside it as
    # `<name>.default`, so a deployment change reached no host that had
    # one (dev#1000). The payload is the deployment's, not the operator's
    # — the operator's layer is the user config, and the Brewfile has
    # none — so the fresh copy becomes the file. Said only when the
    # content changes; a kept copy identical to the file is just removed.
    #
    # @return [void]
    sig { void }
    def adopt_deployment_payload
      DEPLOYMENT_PAYLOAD.each do |name|
        adopt_kept_copy(current: payload_dir / name, kept: payload_dir / "#{name}#{BREW_KEPT_SUFFIX}")
      end
    end

    # One payload file's adoption. Read then move, with no look first:
    # several `dev up`s run at once (one per node worktree of a local plan
    # build) and a kept copy one of them has already moved is the same
    # outcome as none — the mover said so. A move the host refuses is a
    # warning, as every hygiene step's failure is.
    #
    # @param current [Pathname] the payload file
    # @param kept [Pathname] the `.default` brew left beside it
    # @return [void]
    sig { params(current: Pathname, kept: Pathname).void }
    def adopt_kept_copy(current:, kept:)
      fresh = kept.read
      changed = !current.file? || current.read != fresh
      File.rename(kept, current)
      $stderr.puts "dev: #{current.basename}: adopted the deployment's copy (brew had kept the previous one)." if changed
    rescue Errno::ENOENT
      nil
    rescue SystemCallError => e
      $stderr.puts "dev: warning: could not adopt #{kept} as #{current} (#{e.message}) — the deployment's copy stays beside the file."
    end

    # The org Brewfile lives beside the system config.yml — both are the
    # deployment formula's payload into the prefix's etc/dev/.
    #
    # @return [Pathname]
    sig { returns(Pathname) }
    def brewfile_path
      payload_dir / "Brewfile"
    end

    # @return [Pathname] the prefix's etc/dev/, where the deployment's payload lands
    sig { returns(Pathname) }
    def payload_dir
      Pathname(system_config_path.to_s).dirname
    end

    # @return [String, nil] nil on brewless machines (empty layer)
    sig { returns(T.nilable(String)) }
    def system_config_path
      @settings.system_config_path
    end
  end
end
