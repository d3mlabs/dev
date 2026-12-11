# typed: strict
# frozen_string_literal: true

require "etc"
require "open3"
require "pathname"
require "uri"
require "dev/brew_env"
require "dev/host_lock"
require "dev/settings"
require "dev/shadowenv_path"
require "dev/shadowenv_python"
require "dev/shadowenv_ruby"
require_relative "brew_repository"
require_relative "integration"
require_relative "dependency"
require_relative "tap"
require_relative "tap_pinner"

module Dev
  module Deps
    # Installs Homebrew formulae and casks from the lock.
    #
    # install_all installs each formula/cask via brew. It registers taps
    # before the first install and reads what brew has of the whole batch
    # in one `brew list --versions` per kind, so a warm machine pays one
    # brew start.
    #
    # Homebrew assumes one non-root owner of one prefix. When the prefix is
    # not writable by the current user, brew writes (tap, install) escalate
    # to the prefix owner via sudo; the owner is stat'd at runtime. The
    # sudo takes the caller's shape. A human at a terminal — the operator's
    # `dev up` on a Linux build host, where the prefix is the runner user's
    # by rule — is asked for their own password: a project's pins are the
    # operator's own `dev up` to converge, and no job converges their
    # checkout for them (the host half, dev's self-update and the Brewfile,
    # is the jobs' and HostService skips it for a non-owner). A caller with
    # no terminal — a job, the agent — runs `sudo -n`, which refuses rather
    # than hangs on a prompt no one is watching. An escalated argv keeps
    # brew in sudo's command position — a sudoers rule for
    # `<prefix>/bin/brew` by path matches it — and passes the environment a
    # write needs as sudo's own `VAR=value` assignments. No host dev
    # converges grants the agent user such a rule: the agent writes no
    # prefix (pins are the dispatcher's to converge before the job, gems
    # the agent's own home), so for it a refusal is the posture, and the
    # failure says to report the gap as a `WANTED:` rather than escalate.
    # On a single-user machine the prefix is writable and nothing changes.
    #
    # Brew links one keg per formula and deletes the rest on `brew
    # upgrade`/`brew cleanup`, while a lock names one exact version. After
    # installing, the integration puts each locked keg's `bin` on the
    # project PATH through shadowenv and records the formulae in brew's
    # no-cleanup list. Both happen only when the integration knows its
    # project.
    #
    # A lock is enforced by verifying the keg and satisfied by converging
    # it: a formula brew has at another version is brought to the locked
    # version before the verification fails. The lock carries the
    # `tap_commit` at which the formula is that version, so it is installed
    # from the tap checked out there. A pin with no tap commit is upgraded
    # by brew from a refreshed index instead.
    #
    # Env filtering is the caller's; only pass deps that should install.
    #
    # Every brew write runs holding the host-wide brew lock (Dev::HostLock):
    # two processes discovering the same missing keg at once would
    # otherwise meet brew's own per-formula lock, which fails the loser. A
    # keg found missing is converged under the lock, and the Cellar is
    # asked again once the lock is held.
    class BrewIntegration < Integration
      extend T::Sig

      class InstallError < StandardError; end
      class TapRegistrationError < StandardError; end

      # An interpreter pin installed and verified, yet its keg is not in the
      # Cellar to activate: nothing would run under the locked interpreter,
      # which is worse than failing here.
      class KegNotFoundError < StandardError
        extend T::Sig

        # @param formula [String] the formula (e.g. "ruby@4.0.9")
        # @param locked [String] the version the lock pins
        # @param cellar [Pathname, nil] where the keg was looked for
        sig { params(formula: String, locked: String, cellar: T.nilable(Pathname)).void }
        def initialize(formula:, locked:, cellar:)
          super("#{formula} #{locked} has no keg under #{cellar || "(no brew prefix)"} to activate")
        end
      end

      # No keg of a formula is the version the lock pins, and converging
      # did not produce one: brew refused the formula at the lock's tap
      # commit (an old commit's DSL today's brew will not read), or the
      # lock predates tap commits and brew's current formula is not the
      # locked version either. Either way the lock is stale.
      class VersionMismatchError < StandardError
        extend T::Sig

        # @param formula [String] the install spec (e.g. "llvm@18")
        # @param installed [Array<String>] the keg versions brew reports
        # @param locked [String] the version the lock pins
        # @param reason [String, nil] brew's own words, when it refused
        sig { params(formula: String, installed: T::Array[String], locked: String, reason: T.nilable(String)).void }
        def initialize(formula:, installed:, locked:, reason: nil)
          has = installed.empty? ? "no keg of #{formula}" : "#{formula} #{installed.join(", ")}"
          why = reason&.strip&.lines&.first&.strip
          super(
            "brew has #{has} but the lock pins #{locked} and dev could not converge the keg" \
            "#{why ? " (brew: #{why})" : ""} — if brew's formula moved on, run `dev deps update` to re-lock",
          )
        end
      end

      # Pinned-taps mode asked for a formula the lock carries no tap commit
      # for: the lock predates the fact and must be rewritten.
      class UnpinnedFormulaError < StandardError
        extend T::Sig

        # @param name [String] formula name
        sig { params(name: String).void }
        def initialize(name:)
          super("#{name} has no tap_commit in the lock — run `dev deps update` to re-lock before a pinned install")
        end
      end

      # Two formulae of one tap lock it at different commits: a tap is one
      # checkout, so a pinned install cannot serve both. A subset re-lock
      # (`dev deps update <name>`) keeps each other pin's own commit, so
      # this is legitimate; a bare `dev deps update` re-resolves every pin
      # at one HEAD.
      class TapPinConflictError < StandardError
        extend T::Sig

        # @param tap [String] tap slug
        # @param commits [Array<String>] the commits the lock names for it
        sig { params(tap: String, commits: T::Array[String]).void }
        def initialize(tap:, commits:)
          super("the lock pins #{tap} at #{commits.join(" and ")} — run `dev deps update` to re-lock at one commit")
        end
      end

      # An interpreter pin installed for a project the integration knows the
      # root of but not the name: the language activation homes the
      # project's state in the store under its name, so there is nowhere to
      # put it. A dev bug — Registry supplies both from the project context.
      class ProjectNameRequiredError < StandardError
        extend T::Sig

        # @param project_dir [Pathname] the project the pin was installed for
        sig { params(project_dir: Pathname).void }
        def initialize(project_dir:)
          super("an interpreter pin was installed for #{project_dir} without the project's name — BrewIntegration needs project_name: alongside project_dir:")
        end
      end

      # brew itself cannot be asked where its taps live.
      class BrewUnavailableError < StandardError
        extend T::Sig

        # @param stderr [String] what `brew --repository` said
        sig { params(stderr: String).void }
        def initialize(stderr:)
          super("brew --repository failed (#{stderr.strip}) — pinned taps need brew on PATH")
        end
      end

      # `brew update` failed (offline, a remote gone): the index brew has
      # is what the upgrade that follows reads, and the lock's verification
      # decides — so this is a warning, never the install's failure.
      class IndexUpdateError < StandardError
        extend T::Sig

        # @param stderr [String] what `brew update` said
        sig { params(stderr: String).void }
        def initialize(stderr:)
          super("brew update failed (#{stderr.strip})")
        end
      end

      # Environment added in pinned-taps mode: formulae come from the
      # checked-out taps, never the API, and brew does not move them.
      PINNED_ENV = T.let(["HOMEBREW_NO_INSTALL_FROM_API=1", "HOMEBREW_NO_AUTO_UPDATE=1"].freeze, T::Array[String])

      # sudo's words for refusing an escalation, in either shape: headless
      # (`-n`) with no NOPASSWD rule for the owner's brew; a rule without
      # SETENV for the assignments; at a terminal, a caller sudoers does
      # not know, or one who could not answer the prompt.
      # sudo's words for a prompt answered wrongly: the one refusal whose
      # fix is to retype, not to find a sudoer.
      PASSWORD_REFUSAL = "incorrect password attempt"
      SUDO_REFUSALS = T.let(
        [
          "a password is required",
          "not allowed to set the following environment variables",
          "is not in the sudoers file",
          "is not allowed to execute",
          PASSWORD_REFUSAL,
        ].freeze,
        T::Array[String],
      )
      TOOL = "brew"
      # Written after the project Ruby's (510) and before llvm's and xcode's
      # (520). A later file's prepend lands first on PATH, so brew tools
      # sit ahead of the Ruby's bin — which is why a brew row may not name
      # an interpreter the manifest pins (DSL::InterpreterRedeclaredAsBrewError,
      # dev#938) — and llvm and xcode keep the last word on what they set.
      LISP_FILENAME = "515_brew.lisp"

      # The interpreters that are brew pins (Registry's :ruby and :python
      # rows) and the language-specific activation each gets once its keg is
      # installed and on the project PATH: gem env for Ruby, the project
      # venv for Python. Each answers
      # `activate!(keg:, version:, project_root:, project_name:, store:)`.
      # Keyed on the pin's integration symbol, so the step follows the lock,
      # not a formula name.
      INTERPRETERS = T.let(
        { ruby: Dev::ShadowenvRuby, python: Dev::ShadowenvPython }.freeze,
        T::Hash[Symbol, T::Module[T.anything]],
      )

      class << self
        extend T::Sig

        # brew is the host prerequisite: the tools every other integration
        # shells to (xcodes, wwise-cli, the project Ruby) are formulae, so
        # the brew batch installs before every other integration's.
        #
        # @return [Boolean] always true
        sig { override.returns(T::Boolean) }
        def host_prerequisite?
          true
        end
      end

      # @param repository [Repository, nil] source adapter
      # @param store [ArtifactStore, nil] the store whose brew tool cache brew downloads into
      # @param taps [Array<Tap>] Homebrew taps to register before installing
      # @param project_dir [String, Pathname, nil] project root for resolving file:// tap URLs
      # @param project_name [String, nil] the project's package identity
      #   (dev.yml `name`), which the interpreter activations key the
      #   project's store state by; nil with project_dir nil (no project)
      # @param brew_prefix [String, Pathname, nil] the Homebrew prefix
      #   (the machine's, Settings.brew_prefix; injectable for tests; nil =
      #   a machine without brew)
      # @param pin_taps [Boolean] check each formula's tap out at the commit
      #   the lock names and install from the taps instead of brew's API —
      #   the image build's reproducible mode
      # @param tap_pinner [TapPinner, nil] how taps are pinned (built from
      #   `brew --repository` and the declared taps' URLs when nil)
      # @param brew_env [BrewEnv, nil] the user's brew.env, where locked
      #   formulae are recorded as never-clean-up; nil records nothing (a
      #   caller with no user to speak for — tests, an image bootstrap)
      # @param interpreters [Hash{Symbol => Module}] the language activation
      #   for each interpreter pin type, by integration symbol: each answers
      #   `activate!(keg:, version:, project_root:, project_name:, store:)`
      #   and is called after the PATH activation with the locked keg
      #   (INTERPRETERS by default)
      # @param lock [HostLock, nil] the host-wide lock brew writes hold;
      #   nil for the data root's brew lock
      # @param tty [Boolean] whether a human is at the terminal: an
      #   escalated write may then ask them for their password; headless,
      #   sudo never prompts (`-n`) and its refusal is the posture
      # @param ui [Ui] what the install says its work through
      sig do
        params(
          repository: T.nilable(Repository),
          store: T.nilable(ArtifactStore), ui: Ui,
          taps: T::Array[Tap],
          project_dir: T.nilable(T.any(String, Pathname)),
          project_name: T.nilable(String),
          brew_prefix: T.nilable(T.any(String, Pathname)),
          pin_taps: T::Boolean,
          tap_pinner: T.nilable(TapPinner),
          brew_env: T.nilable(BrewEnv),
          interpreters: T::Hash[Symbol, T::Module[T.anything]],
          lock: T.nilable(HostLock),
          tty: T::Boolean,
        ).void
      end
      def initialize(repository:, store:, ui:, taps: [], project_dir: nil, project_name: nil, brew_prefix: Settings.brew_prefix,
        pin_taps: false, tap_pinner: nil, brew_env: nil, interpreters: INTERPRETERS, lock: nil, tty: $stdin.tty?)
        super(repository:, store:, ui:)
        @lock = T.let(lock || HostLock.new(name: TOOL), HostLock)
        @taps = taps
        @project_dir = T.let(project_dir ? Pathname(project_dir) : nil, T.nilable(Pathname))
        @project_name = project_name
        @taps_registered = T.let(false, T::Boolean)
        @brew_prefix = T.let(brew_prefix&.to_s, T.nilable(String))
        @pin_taps = pin_taps
        @tty = tty
        @tap_pinner = tap_pinner
        @brew_env = brew_env
        @interpreters = interpreters
        @batch_formulae = T.let([], T::Array[String])
        @batch_casks = T.let([], T::Array[String])
        @cellar = T.let(nil, T.nilable(T::Hash[String, T::Array[String]]))
        @brew_updated = T.let(false, T::Boolean)
      end

      # @return [Boolean] whether installs pin taps at the lock's commits
      sig { returns(T::Boolean) }
      def pin_taps?
        @pin_taps
      end

      # Install all brew dependencies. Registers taps on first call, and in
      # pinned-taps mode checks every formula's tap out at its locked commit.
      #
      # Tap registration and pinning stay outside the per-dep isolation:
      # every install is predetermined to fail for the same root cause, so
      # it surfaces as one integration-level failure instead of N per-dep
      # echoes.
      #
      # What installed is activated and retained even when something else
      # failed: a half-installed project still runs what it has, and the
      # aggregate error says what it does not.
      #
      # @param dependencies [Array<Dependency>] brew deps to install
      # @raise [TapRegistrationError] if a tap cannot be registered
      # @raise [UnpinnedFormulaError, TapPinConflictError, TapPinner::PinError]
      #   in pinned-taps mode, when the lock cannot pin a tap or git fails to
      # @raise [BrewEnv::WriteError] if the no-cleanup list cannot be written
      # @raise [PartialInstallError] if any dep fails; the rest were attempted
      sig { params(dependencies: T::Array[Dependency]).void }
      def install_all(dependencies)
        ensure_taps_registered
        casks, formulae = dependencies.partition { |dep| dep.metadata["cask"] }
        pin_taps!(formulae) if @pin_taps
        begin_batch!(formulae: formulae.map { |dep| formula_name(dep) }, casks: casks.map(&:name))
        satisfied = T.let([], T::Array[String])
        failures = collect_failures(dependencies) do |dep|
          wrote = dep.metadata["cask"] ? install_cask(dep) : install_formula(dep)
          satisfied << pin_label(dep) unless wrote
        end
        # The pins brew already had, as one fact: a warm install's frame
        # says what it found rather than nothing.
        @ui.note("{{v}} #{satisfied.join(", ")} already installed") if satisfied.any?
        failed = failures.map(&:first)
        installed_formulae = dependencies.reject { |dep| dep.metadata["cask"] || failed.include?(dep.name) }
        activate!(installed_formulae)
        activate_interpreters!(installed_formulae)
        retain!(installed_formulae)
        raise PartialInstallError, failures if failures.any?
      end

      # The Cellar keg of an installed pin, for a caller that runs the keg's
      # binaries by path rather than through a project's activation — a
      # self-contained tree runs under the Ruby its own lock pins.
      #
      # @param dep [Dependency] a formula pin this integration installed
      # @return [Pathname] the keg whose version is the locked one
      # @raise [KegNotFoundError] if the Cellar has no keg at the locked version
      sig { params(dep: Dependency).returns(Pathname) }
      def keg(dep)
        keg_dir(dep) || raise(KegNotFoundError.new(formula: formula_name(dep), locked: dep.version.to_s, cellar: cellar_dir(dep)))
      end

      private

      # Run each installed interpreter pin's language activation against its
      # keg — after the PATH activation, so the keg's bin is already on the
      # project PATH when the gem env or venv is built on it.
      #
      # @param formulae [Array<Dependency>] the formulae that installed
      # @return [void]
      # @raise [KegNotFoundError] if an interpreter's keg is not in the Cellar
      # @raise [ProjectNameRequiredError] if an interpreter installed for a
      #   project whose name the integration was not given
      sig { params(formulae: T::Array[Dependency]).void }
      def activate_interpreters!(formulae)
        project_dir = @project_dir
        return unless project_dir

        formulae.each do |dep|
          activation = @interpreters[dep.integration]
          locked = dep.version
          next unless activation && locked

          keg = keg_dir(dep)
          raise KegNotFoundError.new(formula: formula_name(dep), locked:, cellar: cellar_dir(dep)) unless keg

          project_name = @project_name
          raise ProjectNameRequiredError.new(project_dir:) unless project_name

          # T.unsafe: the activation is a module answering activate! by
          # contract (INTERPRETERS); its own sig validates at runtime.
          T.unsafe(activation).activate!(keg:, version: locked, project_root: project_dir, project_name:, store: store!)
        end
      end

      # Put each locked keg's `bin` on the project PATH through shadowenv.
      # A formula that locked no version (a tap formula brew reports none
      # for) or whose keg has no `bin` contributes nothing; the provide
      # record still names every formula so the file reads as the lock does.
      #
      # @param formulae [Array<Dependency>] the formulae that installed
      # @return [void]
      sig { params(formulae: T::Array[Dependency]).void }
      def activate!(formulae)
        project_dir = @project_dir
        return unless project_dir

        activated = formulae.map { |dep| [formula_name(dep), dep.version].compact.join("@") }.sort.join(" ")
        bins = formulae.filter_map { |dep| keg_bin(dep) }
        written = ShadowenvPath.setup!(project_root: project_dir, filename: LISP_FILENAME, provide: ["brew", activated], paths: bins)
        @ui.note("{{v}} activated #{bins.size} keg bin(s) on the project PATH (.shadowenv.d/#{LISP_FILENAME})") if written
      end

      # The `bin` of the keg whose version is the locked one, if both exist.
      # Kegs are named by brew's full version, revision suffix included
      # (`18.1.8_1`), which is why the Cellar is listed rather than the
      # path built from the lock.
      #
      # @param dep [Dependency]
      # @return [String, nil]
      sig { params(dep: Dependency).returns(T.nilable(String)) }
      def keg_bin(dep)
        bin = keg_dir(dep)&.join("bin")
        bin&.directory? ? bin.to_s : nil
      end

      # The keg whose version is the locked one, if the Cellar has it.
      #
      # @param dep [Dependency]
      # @return [Pathname, nil]
      sig { params(dep: Dependency).returns(T.nilable(Pathname)) }
      def keg_dir(dep)
        locked = dep.version
        cellar = cellar_dir(dep)
        return nil if locked.nil? || cellar.nil? || !cellar.directory?

        cellar.children.find { |child| child.directory? && child.basename.to_s.sub(/_\d+\z/, "") == locked }
      end

      # The formula's Cellar directory, if brew's prefix is known.
      #
      # @param dep [Dependency]
      # @return [Pathname, nil]
      sig { params(dep: Dependency).returns(T.nilable(Pathname)) }
      def cellar_dir(dep)
        prefix = brew_prefix
        return nil if prefix.nil?

        Pathname(prefix) / "Cellar" / formula_name(dep)
      end

      # Tell brew never to clean up the locked formulae. Skipped when brew
      # writes are escalated to another prefix owner: brew.env is per user,
      # and the user whose `brew cleanup` matters is the owner, not us.
      #
      # @param formulae [Array<Dependency>] the formulae that installed
      # @return [void]
      # @raise [BrewEnv::WriteError]
      sig { params(formulae: T::Array[Dependency]).void }
      def retain!(formulae)
        brew_env = @brew_env
        return unless brew_env && @project_dir
        return if formulae.empty?

        unless escalation.empty?
          @ui.note("brew writes are escalated to the prefix owner; not recording locked formulae in this user's brew.env")
          return
        end

        brew_env.retain!(formulae.map { |dep| formula_name(dep) })
      end

      # The formula brew knows the dep as: `name@suffix` for a versioned
      # declaration, the bare name otherwise.
      #
      # @param dep [Dependency]
      # @return [String]
      sig { params(dep: Dependency).returns(String) }
      def formula_name(dep)
        suffix = dep.metadata["version_suffix"]
        suffix ? "#{dep.name}@#{suffix}" : dep.name
      end

      # The pin as a fact names it: the cask token, or the formula and the
      # version the lock pins (`llvm@18 18.1.8`).
      #
      # @param dep [Dependency]
      # @return [String]
      sig { params(dep: Dependency).returns(String) }
      def pin_label(dep)
        return dep.name if dep.metadata["cask"]

        [formula_name(dep), dep.version].compact.join(" ")
      end

      # Register all configured taps (idempotent — runs once).
      sig { void }
      def ensure_taps_registered
        return if @taps_registered

        @taps.each { |tap| register_tap(tap) }
        setup_tap_env
        @taps_registered = true
      end

      # Register a single Homebrew tap (escalated to the prefix owner when
      # the prefix is not ours — see the class doc). A step: `brew tap`
      # runs with the terminal (its clone's progress, sudo's prompt).
      #
      # @param tap [Tap] tap to register
      # @raise [TapRegistrationError] if `brew tap` fails
      sig { params(tap: Tap).void }
      def register_tap(tap)
        project_dir = @project_dir
        url = tap.url
        source = if tap.local? && project_dir && url
          resolve_file_url(url, project_dir)
        elsif url
          url.to_s
        end
        tap_args = source ? [tap.name, source] : [tap.name]
        @ui.step("Registering the tap #{tap.name}#{escalation_suffix}") do
          success = system(*T.unsafe(escalation), brew_executable, "tap", *tap_args)
          raise TapRegistrationError, "brew tap #{tap_args.join(" ")} failed#{escalation_hint}" unless success
        end
      end

      # Set TAP_NAME and LOCAL_TAP_DIR env vars for the first local tap.
      sig { void }
      def setup_tap_env
        project_dir = @project_dir
        return unless project_dir

        local_tap = @taps.find(&:local?)
        return unless local_tap

        ENV["TAP_NAME"] = local_tap.name
        url = local_tap.url
        ENV["LOCAL_TAP_DIR"] = resolve_file_url(url, project_dir) if url
      end

      # Resolve a file:// URI to an absolute path relative to project_dir.
      #
      # @param uri [URI::Generic] file:// URI
      # @param project_dir [Pathname] project root ./ paths resolve against
      # @return [String] absolute path
      sig { params(uri: URI::Generic, project_dir: Pathname).returns(String) }
      def resolve_file_url(uri, project_dir)
        path = uri.path.to_s
        # T.must: start_with?("./") guarantees at least two leading chars.
        path = (project_dir / T.must(path[2..])).to_s if path.start_with?("./")
        File.expand_path(path)
      end

      # Install a Homebrew formula.
      #
      # The install target is the versioned formula (e.g. "llvm@18"), built from
      # the declared version *suffix* in metadata — never the resolved stable
      # version (dep.version), which is a record like "18.1.8" and is not a valid
      # formula name (there is no "llvm@18.1.8").
      #
      # After the install step the keg is verified against the lock: brew
      # installs whatever its registry currently has, so the lock only means
      # something if the result is checked (the B half of reproducible brew)
      # — and a keg at another version is converged before the check fails.
      #
      # @param dep [Dependency]
      # @return [Boolean] whether brew was written to — false for a pin it
      #   already had at the locked version
      # @raise [InstallError] if a brew write fails
      # @raise [TapPinner::PinError] if converging cannot pin the formula's
      #   tap at the lock's commit
      # @raise [VersionMismatchError] if no keg is the locked version
      sig { params(dep: Dependency).returns(T::Boolean) }
      def install_formula(dep)
        formula = formula_name(dep)
        installed = converge_missing!(formula) { run_brew_install(dep.name, install_spec(dep)) }

        locked = dep.version
        converged = locked ? verify_installed!(dep, formula, locked) : false
        installed || converged
      end

      # Fail unless one of the formula's kegs is the locked version, after
      # converging the Cellar when none is. Brew's own revision suffix
      # (`_1`) is not part of the upstream version and is ignored.
      #
      # Pinned-taps mode never converges: the formula comes from its tap at
      # the locked commit, which is the whole install path there, and a
      # `brew update` would move the checkout the pin just made.
      #
      # @param dep [Dependency]
      # @param formula [String] the formula (e.g. "llvm@18")
      # @param locked [String] the version the lock pins
      # @return [Boolean] whether the Cellar had to be converged
      # @raise [VersionMismatchError]
      # @raise [TapPinner::PinError] if the formula's tap cannot be pinned
      sig { params(dep: Dependency, formula: String, locked: String).returns(T::Boolean) }
      def verify_installed!(dep, formula, locked)
        installed = installed_versions(formula)
        return false if installed.include?(locked)

        unless @pin_taps
          converge!(dep, formula, locked, installed)
          installed = installed_versions(formula)
          return true if installed.include?(locked)
        end

        raise VersionMismatchError.new(formula:, installed:, locked:)
      end

      # Bring the formula to the locked version: install it from its tap
      # checked out at the commit the lock names, or, for a lock with no tap
      # commit, have brew upgrade it from a refreshed index.
      #
      # @param dep [Dependency]
      # @param formula [String]
      # @param locked [String]
      # @param installed [Array<String>] the keg versions brew has
      # @return [void]
      # @raise [VersionMismatchError] if brew refuses the pinned formula
      # @raise [TapPinner::PinError, InstallError]
      sig { params(dep: Dependency, formula: String, locked: String, installed: T::Array[String]).void }
      def converge!(dep, formula, locked, installed)
        has = installed.empty? ? "absent" : installed.join(", ")
        @ui.note("#{formula} is #{has} here — converging to the locked #{locked}")
        spec = install_spec(dep)
        commit = dep.metadata[BrewRepository::TAP_COMMIT]
        if commit
          install_pinned!(dep, spec, formula, locked, installed, T.let(commit, String))
        else
          upgrade!(spec)
        end
      end

      # Install the formula from its tap at the lock's commit, with brew
      # reading the tap and not its API. A formula at that commit is
      # written for the brew of its day — a bottle block's
      # `manifest_sha256` is read by brew 7.0.14 and refused by the one
      # before — and a brew that nothing updates (a container's, every
      # brew dev runs with HOMEBREW_NO_AUTO_UPDATE) falls behind the taps
      # the lock moves to, so brew itself is brought current first, once
      # per batch. brew links a newer keg over the linked one (an upgrade)
      # but refuses an older keg under it, so when the plain install leaves
      # no locked keg the second one skips brew's link and keg-only checks
      # — the project activates the keg by path, and brew's link stays the
      # user's. The pin is scoped to this install: the tap is restored
      # whatever brew did, so a developer's brew reads its usual sources
      # again.
      #
      # @param dep [Dependency]
      # @param spec [String] the install spec
      # @param formula [String]
      # @param locked [String]
      # @param installed [Array<String>] the keg versions brew had
      # @param commit [String] the tap commit the lock names
      # @return [void]
      # @raise [VersionMismatchError] if brew refuses both installs
      # @raise [TapPinner::PinError] if the tap cannot be pinned
      sig do
        params(dep: Dependency, spec: String, formula: String, locked: String, installed: T::Array[String], commit: String).void
      end
      def install_pinned!(dep, spec, formula, locked, installed, commit)
        tap = T.let(dep.metadata["tap"] || BrewRepository::CORE_TAP, String)
        update_brew!
        announce("Installing #{spec} #{locked} from #{tap} at #{commit[0, 12]}") do
          tap_pinner.pin!(tap, commit)
          begin
            install_from_pinned_tap!(spec, formula, locked, installed)
          ensure
            tap_pinner.restore!(tap)
          end
        end
      end

      # The two installs under a pinned tap: the plain one, and when it
      # leaves no locked keg, the one that skips brew's link and keg-only
      # checks.
      #
      # @param spec [String] the install spec
      # @param formula [String]
      # @param locked [String]
      # @param installed [Array<String>] the keg versions brew had
      # @return [void]
      # @raise [VersionMismatchError] if brew refuses both installs
      sig { params(spec: String, formula: String, locked: String, installed: T::Array[String]).void }
      def install_from_pinned_tap!(spec, formula, locked, installed)
        _err, success = brew_write(["install", *spec.split], pinned: true)
        return if success && installed_versions(formula).include?(locked)

        err, success = brew_write(["install", "--force", "--skip-link", *spec.split], pinned: true)
        raise VersionMismatchError.new(formula:, installed:, locked:, reason: err) unless success
      end

      # Bring brew itself current before the batch's first pinned install
      # (install_pinned!), once: `brew update` moves brew to its latest
      # release and every tap to its head, and the pin then checks the tap
      # out at the lock's commit. Offline, a warning: the install decides.
      #
      # @return [void]
      sig { void }
      def update_brew!
        return if @brew_updated

        @brew_updated = true
        brew_update!(announcing: "Updating brew", or_else: "installing with the brew this machine has")
      end

      # No tap commit to pin (a lock written before they were recorded):
      # refresh brew's index (a checkpoint's is as old as the checkpoint)
      # and let brew upgrade the formula. This converges a machine behind
      # the lock; a lock behind brew stays mismatched, and the verification
      # says so. An offline `brew update` is a warning — the upgrade and
      # the verification decide.
      #
      # @param spec [String] the install spec
      # @return [void]
      # @raise [InstallError] if brew upgrade fails
      sig { params(spec: String).void }
      def upgrade!(spec)
        brew_update!(announcing: "Refreshing brew's index", or_else: "upgrading from the index brew has")
        announce("Upgrading #{spec}") { brew_write!(["upgrade", spec]) }
      end

      # One `brew update`, announced, its failure a warning: raised inside
      # the announcement so it closes as the failure it was, then said as
      # a note right after, with what the caller does instead.
      #
      # @param announcing [String] the announcement
      # @param or_else [String] what happens without the update
      # @return [void]
      sig { params(announcing: String, or_else: String).void }
      def brew_update!(announcing:, or_else:)
        announce(announcing) do
          err, success = brew_write(["update"])
          raise IndexUpdateError.new(stderr: err) unless success
        end
      rescue IndexUpdateError => e
        @ui.note("{{x}} #{e.message} — #{or_else}")
      end

      # The spec brew installs the dep by: the formula, tap-qualified for a
      # tap formula.
      #
      # @param dep [Dependency]
      # @return [String]
      sig { params(dep: Dependency).returns(String) }
      def install_spec(dep)
        tap = dep.metadata["tap"]
        tap ? "#{tap}/#{formula_name(dep)}" : formula_name(dep)
      end

      # The keg versions brew has for a formula, revision suffixes stripped.
      #
      # @param formula [String] a formula of the current batch
      # @return [Array<String>] empty when brew has none
      sig { params(formula: String).returns(T::Array[String]) }
      def installed_versions(formula)
        cellar.fetch(formula, [])
      end

      # Name the formulae and casks one install_all is about: what the
      # Cellar is read for. Forgets any earlier batch's reading.
      #
      # @param formulae [Array<String>] formula names (`llvm@18`, not `llvm`)
      # @param casks [Array<String>] cask tokens
      # @return [void]
      sig { params(formulae: T::Array[String], casks: T::Array[String]).void }
      def begin_batch!(formulae:, casks:)
        @batch_formulae = formulae
        @batch_casks = casks
        @cellar = nil
        @brew_updated = false
      end

      # What brew has installed of the batch, by name: read on first need
      # and held until a write, so a batch of N already-installed formulae
      # costs one brew start for the formulae and one for the casks (each
      # `brew list` boots brew's Ruby). A formula and a cask sharing a name
      # share the entry; dev declares one or the other.
      #
      # @return [Hash{String => Array<String>}] installed versions by name,
      #   revision suffixes stripped; a name brew lacks has no entry
      sig { returns(T::Hash[String, T::Array[String]]) }
      def cellar
        @cellar ||= begin
          listing = T.let({}, T::Hash[String, T::Array[String]])
          listing.merge!(list_versions("--formula", @batch_formulae)) unless @batch_formulae.empty?
          listing.merge!(list_versions("--cask", @batch_casks)) unless @batch_casks.empty?
          listing
        end
      end

      # Ask brew for the versions it has of the named formulae or casks.
      # `brew list --versions` prints one line per name it has and exits 1
      # when any name is missing, so stdout is the answer and the status is
      # not. No brew at all reads as nothing installed: the install that
      # follows fails in brew's own words, as it always did.
      #
      # @param kind [String] `--formula` or `--cask`
      # @param names [Array<String>]
      # @return [Hash{String => Array<String>}]
      sig { params(kind: String, names: T::Array[String]).returns(T::Hash[String, T::Array[String]]) }
      def list_versions(kind, names)
        out, _err, _status = T.unsafe(Open3).capture3("brew", "list", "--versions", kind, *names)
        out.lines.to_h do |line|
          name, *versions = T.let(line.split, T::Array[String])
          [T.must(name), versions.map { |version| version.sub(/_\d+\z/, "") }]
        end
      rescue Errno::ENOENT
        {}
      end

      # Install a Homebrew cask.
      #
      # @param dep [Dependency]
      # @return [Boolean] whether brew was written to — false for a cask it had
      # @raise [InstallError] if brew install --cask fails
      sig { params(dep: Dependency).returns(T::Boolean) }
      def install_cask(dep)
        converge_missing!(dep.name) { run_brew_install(dep.name, "--cask #{dep.name}") }
      end

      # Install a formula or cask brew lacks, under the host lock, asking
      # brew again once the lock is held: the previous holder — another
      # slot's install of the same lock, a human's `dev up` — may have put
      # it there, and a second `brew install` is what the lock exists to
      # avoid. A name brew has costs no lock and no second question.
      #
      # @param name [String] formula (`llvm@18`) or cask name
      # @yield installs it
      # @return [Boolean] whether the block ran — false when brew had it
      sig { params(name: String, blk: T.proc.void).returns(T::Boolean) }
      def converge_missing!(name, &blk)
        return false if brew_installed?(name)

        @lock.synchronize do
          @cellar = nil
          return false if brew_installed?(name)

          yield
          true
        end
      end

      # Whether brew has a formula or cask of the current batch at any version.
      #
      # @param name [String] formula (`llvm@18`) or cask name
      # @return [Boolean]
      sig { params(name: String).returns(T::Boolean) }
      def brew_installed?(name)
        cellar.key?(name)
      end

      # Run `brew install` with the given spec, announced.
      #
      # @param name [String] dependency name (for error messages)
      # @param spec [String] full install spec (e.g. "cmake@3.31.4")
      # @raise [InstallError] if brew exits non-zero
      sig { params(name: String, spec: String).void }
      def run_brew_install(name, spec)
        announce("Installing #{spec}") { brew_write!(["install", *spec.split]) }
      end

      # Announce one brew write the way its tier of trust reads: a spin
      # when brew is ours (captured, parsed), a step when the write is
      # escalated and sudo owns the terminal.
      #
      # @param name [String] in the progressive: "Installing llvm@18"
      # @yieldreturn the block's value, answered
      sig { type_parameters(:T).params(name: String, blk: T.proc.returns(T.type_parameter(:T))).returns(T.type_parameter(:T)) }
      def announce(name, &blk)
        return @ui.spin(name, &blk) if escalation.empty?

        @ui.step("#{name}#{escalation_suffix}", &blk)
      end

      # What an escalated action's name ends with: whose brew it writes.
      #
      # @return [String] "" when not escalated
      sig { returns(String) }
      def escalation_suffix
        owner = escalation.last
        owner ? " (sudo -u #{owner})" : ""
      end

      # Run a brew write and fail when it does.
      #
      # @param args [Array<String>] brew's argv (e.g. ["upgrade", "cmake"])
      # @return [void]
      # @raise [InstallError] if brew exits non-zero
      sig { params(args: T::Array[String]).void }
      def brew_write!(args)
        err, success = brew_write(args)
        return if success

        command = "brew #{args.join(" ")}"
        raise InstallError, refused_escalation_message(command, err) if sudo_refused?(err)

        raise InstallError, "#{command} failed: #{err}"
      end

      # What a refused escalation means, by the caller's shape. At a
      # terminal, sudo asked and was not satisfied — the password was
      # wrong (retype it), or the caller is no sudoer on this host (a
      # sudoer's `dev up`); sudo has already said which, so the message
      # only names the fix. Headless, this user holds no rule to
      # run the owner's brew, and dev converges none — the agent writes no
      # prefix, so the pin is the prefix owner's to converge (the
      # dispatcher's `dev deps install` before the job) and the job reports
      # the gap in `WANTED:` posture instead of escalating. Never a
      # register remedy: register retires such a rule, it does not write one.
      #
      # @param command [String] the brew write, e.g. "brew install cmake"
      # @param err [String] the write's stderr, sudo's refusal in it
      # @return [String]
      sig { params(command: String, err: String).returns(String) }
      def refused_escalation_message(command, err)
        owner = escalation.last
        if @tty
          if err.include?(PASSWORD_REFUSAL)
            return "#{command} runs as #{owner} and your password was not accepted — re-run `dev up` and retype it"
          end

          return "#{command} runs as #{owner} and you cannot sudo on this host — have a sudoer run `dev up` in this checkout"
        end

        "#{command} needs the prefix owner (#{owner}) and sudo -n was refused — this user holds no brew edge, by " \
          "design: the agent writes no prefix (pins are the dispatcher's to converge before the job, gems are the " \
          "agent's own home). Report the gap rather than escalate: `WANTED: #{command} as #{owner} — <what needed it>`"
      end

      # Run a brew write — install, upgrade, update — escalated to the
      # prefix owner when the prefix is not ours (see the class doc) and
      # under brew's env, reporting rather than raising. A write may have
      # changed the Cellar, so its reading is dropped: the next question
      # asks brew again.
      #
      # @param args [Array<String>] brew's argv
      # @param pinned [Boolean] read the formula from its checked-out tap,
      #   not brew's API (a converge under a scoped pin; always in
      #   pinned-taps mode)
      # @return [[String, Boolean]] brew's stderr and whether it succeeded
      sig { params(args: T::Array[String], pinned: T::Boolean).returns([String, T::Boolean]) }
      def brew_write(args, pinned: @pin_taps)
        @lock.synchronize do
          _out, err, status = T.unsafe(Open3).capture3(*brew_command(args, pinned:))
          @cellar = nil
          # success? is nil when the process did not exit normally — a failure.
          [err, status.success? || false]
        end
      end

      # The full argv of a brew write. Every write carries brew's download
      # cache in the store (so the host, the container and a cold run share
      # one, and `dev cache gc` can reclaim it) plus the pinned-taps
      # variables when pinning — as argv, not a Ruby env hash, so they
      # survive sudo's `env_reset`. Unescalated: `env VAR=… brew args`.
      # Escalated: `sudo [-n] -u <owner> VAR=… <prefix>/bin/brew args` —
      # the assignments are sudo's own (sudoers matches the command, and an
      # `env` in that position would never match a rule for brew), and the
      # executable is the prefix's own brew by path.
      #
      # @param args [Array<String>] brew's argv
      # @param pinned [Boolean] whether to add the pinned-taps variables
      # @return [Array<String>]
      sig { params(args: T::Array[String], pinned: T::Boolean).returns(T::Array[String]) }
      def brew_command(args, pinned:)
        assignments = ["HOMEBREW_CACHE=#{store!.tool_cache(TOOL)}", *(pinned ? PINNED_ENV : [])]
        sudo = escalation
        return ["env", *assignments, "brew", *args] if sudo.empty?

        [*sudo, *assignments, brew_executable, *args]
      end

      # The brew an escalated write runs: the prefix's own, by path — a
      # sudoers rule for brew names that path, and the caller's PATH is
      # nobody's promise. Bare `brew` when not escalated.
      #
      # @return [String]
      sig { returns(String) }
      def brew_executable
        prefix = brew_prefix
        return "brew" if prefix.nil? || escalation.empty?

        File.join(prefix, "bin", "brew")
      end

      # Check each formula's tap out at the one commit the lock names for it.
      #
      # @param formulae [Array<Dependency>] the formula deps (casks excluded)
      # @return [void]
      # @raise [UnpinnedFormulaError] if a formula locked no tap commit
      # @raise [TapPinConflictError] if a tap is locked at two commits
      # @raise [TapPinner::PinError] if git fails
      sig { params(formulae: T::Array[Dependency]).void }
      def pin_taps!(formulae)
        pins = formulae.map do |dep|
          commit = dep.metadata[BrewRepository::TAP_COMMIT]
          raise UnpinnedFormulaError.new(name: dep.name) unless commit

          [T.let(dep.metadata["tap"] || BrewRepository::CORE_TAP, String), T.let(commit, String)]
        end
        pins.group_by(&:first).each do |tap, pairs|
          commits = pairs.map(&:last).uniq
          raise TapPinConflictError.new(tap:, commits:) if commits.length > 1

          tap_pinner.pin!(tap, T.must(commits.first))
        end
      end

      # The pinner: injected, else brew's taps directory with the declared
      # taps' URLs (a declared tap may live anywhere; undeclared ones are
      # GitHub taps by brew's convention).
      #
      # @return [TapPinner]
      # @raise [BrewUnavailableError] if `brew --repository` fails
      sig { returns(TapPinner) }
      def tap_pinner
        @tap_pinner ||= begin
          out, err, status = Open3.capture3("brew", "--repository")
          raise BrewUnavailableError.new(stderr: err) unless status.success?

          urls = @taps.filter_map { |tap| [tap.name, tap.url.to_s] if tap.url }.to_h
          TapPinner.new(taps_root: Pathname(out.strip) / "Library" / "Taps", remote_urls: urls)
        end
      end

      # argv prefix for brew write commands: empty when the prefix is
      # writable by the current user, sudo to the stat'd prefix owner
      # otherwise — asking the caller's password at a terminal (sudo's
      # prompt and its reading both go to the tty, so a captured write
      # still prompts; the sudo session caches the answer for the batch),
      # `-n` without one so a missing sudoers edge fails fast instead of
      # hanging on a prompt no one is watching.
      #
      # @return [Array<String>]
      sig { returns(T::Array[String]) }
      def escalation
        prefix = brew_prefix
        return [] if prefix.nil? || File.writable?(prefix)

        ["sudo", *(@tty ? [] : ["-n"]), "-u", T.must(Etc.getpwuid(File.stat(prefix).uid)).name]
      end

      # Remediation appended to escalated tap failures: the two facts that
      # break them — a path the owner cannot read, and a refused sudo,
      # which reads by the caller's shape as #refused_escalation_message
      # does (the tap streams, so its stderr is above, not here): a retyped
      # password or a sudoer's `dev up` at a terminal, the agent's
      # `WANTED:` posture headless.
      #
      # @return [String] "" when not escalated
      sig { returns(String) }
      def escalation_hint
        owner = escalation.last
        return "" unless owner

        if @tty
          return " (escalated to the brew prefix owner #{owner}: any local tap path must be readable by them; if sudo " \
            "refused, retype your password or have a sudoer run `dev up` here)"
        end

        " (escalated to the brew prefix owner #{owner}: any local tap path must be readable by them; a sudo " \
          "refusal means this user holds no brew edge, by design — the agent writes no prefix, so report the gap " \
          "as `WANTED: brew tap <tap> as #{owner} — <what needed it>` rather than escalate)"
      end

      # The Homebrew prefix. nil when the machine has no brew — writes then
      # run unescalated and surface brew's own error.
      #
      # @return [String, nil]
      sig { returns(T.nilable(String)) }
      attr_reader :brew_prefix

      # @param err [String] a brew invocation's stderr
      # @return [Boolean] whether sudo refused (SUDO_REFUSALS) — either way
      #   this user may not write the owner's prefix
      sig { params(err: String).returns(T::Boolean) }
      def sudo_refused?(err)
        SUDO_REFUSALS.any? { |refusal| err.include?(refusal) }
      end
    end
  end
end
