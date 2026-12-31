# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "yaml"
require_relative "version"

module Dev
  # Global (per-machine) settings — the seam where an org's identity enters
  # a generic dev install (dev is public and hardcodes no org content).
  # Per-key resolution is layered, gitconfig-style:
  #
  #   1. ENV var (DEV_PLANS_REPO, DEV_KNOWLEDGE_REPO,
  #      DEV_DEPLOYMENT_FORMULA) — CI/fleet management, no files needed
  #   2. user file: ~/.config/dev/config.yml (or $XDG_CONFIG_HOME/dev/…) —
  #      individuals and per-user overrides
  #   3. system file: <brew prefix>/etc/dev/config.yml — shipped by an
  #      org's deployment formula into the machine's brew prefix
  #      (Settings.brew_prefix; see docs/configuration.md, "Two formulas")
  #
  # Keys:
  #
  #   plans_repo: d3mlabs/plans
  #   knowledge_repo: d3mlabs/knowledge
  #   deployment_formula: d3mlabs/d3mlabs/dev
  #   container_engine: colima
  #   engine_resources: enforce
  #   default_org: d3mlabs
  #   lifecycle.runner: ue-engine-hosted
  #   plan.runner: ai-build
  #   plan.driver: d3mlabs-buildhost
  #   plan.jobs: 2
  #   plan.watch_tick: 30
  #   plan.split_hold: true
  #   agent.provider: <catalogue name>
  #   agent.models.default: <model id>
  #   agent.providers:
  #     <name>: { command: [...], auth: { env: VAR }, install: "...", extensions: {} }
  #
  # `plans_repo` is the org-wide plans repo that `dev plan new --org` /
  # `dev plan link --org` target. `knowledge_repo` is the org knowledge repo
  # dev keeps a machine-local cache of. `deployment_formula` is the brew
  # formula `dev up`'s self-update upgrades — the deployment names itself
  # (see Dev::HostService). `default_org` is the GitHub org a bare
  # `dev clone <repo>` expands under. `lifecycle.runner` is the runner
  # label a lifecycle verb that must leave this machine goes to by
  # default, ahead of the repo's enrolled runner ("build-check
  # goes hosted" as user state, never a `dev.yml` key). `plan.runner` is
  # the label `dev plan build` dispatches a node's pass to — the build
  # label of the `agent` role, shipped by the deployment that ships the
  # roles; a label names a role, and every pool of that role carries it
  # whoever owns the repo. `plan.driver` is the GitHub login a plan driver
  # on this machine drives as — the identity every dispatch it makes
  # carries (plans#139); unset, a laptop drives as its token's login,
  # and a job, whose App token has none, is refused. `plan.jobs` is this
  # machine's cap on how many node passes `dev plan build --local` runs
  # at once; unset, every ready node runs. `plan.watch_tick` is the
  # seconds a watching driver on this machine waits between
  # re-derivations; thirty unset. `plan.split_hold` is whether `dev plan
  # split --apply` holds a plan before adding nodes to it; true unset,
  # `false` for a deployment that reviews nowhere. `agent.provider`
  # names the ACP agent `dev agent run` drives (a Dev::Agent::Catalogue
  # entry), `agent.models.default` the model it is set to when neither the
  # caller nor the project names one, and `agent.providers` declares
  # agents the shipped catalogue lacks. Leaving a nilable key unset turns
  # its feature off.
  #
  # A key dev stopped reading stays known one release as an unused alias
  # (the one-release-alias rule): set in any layer, it is honoured
  # nowhere and reported through #unused_aliases — `dev config list`
  # annotates its row, the verb that once read it says so — and the next
  # release drops it.
  class Settings
    extend T::Sig

    class MissingSettingError < RuntimeError; end

    # A key is set, in some layer, to a value outside its allowed set.
    class InvalidSettingError < RuntimeError; end

    # A retired key still set somewhere: where, to what, and why nothing
    # reads it anymore.
    class UnusedAlias < T::Struct
      extend T::Sig

      const :key, String
      const :env, String
      const :value, String
      const :source, Symbol
      const :reason, String

      # @return [String] the one-line report, as `dev config list` and the verbs print it
      sig { returns(String) }
      def line
        "#{key} is set to `#{value}` (from #{source}) and unused: #{reason} — remove it (or unset #{env}); the key is dropped next release."
      end
    end

    # What `engine_resources` may be set to: `enforce` (default) fails a
    # containerized command on an engine below the repo's resources hint;
    # `warn` prints the shortfall and carries on — the escape hatch for a
    # machine that simply cannot meet the hint.
    ENGINE_RESOURCES_MODES = T.let(%w[enforce warn].freeze, T::Array[String])

    # The key as `dev config set` spells it; dotted after the verbs it
    # steers, the way git spells `remote.origin.url`.
    LIFECYCLE_RUNNER_KEY = "lifecycle.runner"

    # The runner label a node's pass is dispatched to: a role's build
    # label, which the deployment that ships the roles names.
    PLAN_RUNNER_KEY = "plan.runner"

    # The label a sub-plan's driver was dispatched to, until plans#139
    # made one driver drive the whole tree: a sub-plan is derived from
    # its nodes and never started, so nothing is dispatched to it. An
    # unused alias this release (DEPRECATED_KEYS), gone the next.
    PLAN_DRIVER_RUNNER_KEY = "plan.driver_runner"

    # The GitHub login a plan driver on this machine drives as (plans#139,
    # *identity is declared, with the login as the laptop's default*): a
    # fact of the machine and its token, never a checkout's. Unset, the
    # driver's token stands in — its login on a laptop; a job's App token
    # has none and is refused (Dev::Plan::DriverIdentity).
    PLAN_DRIVER_KEY = "plan.driver"

    # The machine's cap on concurrent local node passes: a fact of the
    # machine (what it can carry), so the user file's, never the
    # deployment's or a dev.yml's.
    PLAN_JOBS_KEY = "plan.jobs"

    # The seconds a watching plan driver waits between re-derivations
    # (plans#136): how often one driver reads GitHub against one login's
    # hour — a fact of the machine and its budget, as `plan.jobs` is,
    # never a checkout's. Every driver on the machine reads the one
    # value, whichever checkout it was started from.
    PLAN_WATCH_TICK_KEY = "plan.watch_tick"

    # The tick a machine that names none runs at: thirty seconds.
    DEFAULT_PLAN_WATCH_TICK = 30

    # Whether `dev plan split --apply` puts `held` on a plan whose root
    # lacks it before the first node is created (plans#137): a re-run's
    # nodes otherwise land in front of a driver ticking on the plan, a
    # spec nobody has read. Whether a team reviews before building is the
    # deployment's policy, so the key is dev's, never a checkout's.
    PLAN_SPLIT_HOLD_KEY = "plan.split_hold"

    # What a flag-valued key may be set to, as `dev config set` and a
    # hand edit spell it.
    FLAG_VALUES = T.let(%w[true false].freeze, T::Array[String])

    # The ACP agent `dev agent run` drives, by its catalogue name.
    AGENT_PROVIDER_KEY = "agent.provider"

    # The model a session is set to when nothing closer names one
    # (Dev::Agent::ModelSelection) — the deployment's layer by intention;
    # read with #lookup, since its layer decides whether it applies.
    AGENT_DEFAULT_MODEL_KEY = "agent.models.default"

    # Custom catalogue rows, a mapping of name → provider row. Not a
    # KNOWN_KEYS entry: its value is a mapping, which no ENV variable and
    # no `dev config set` spells.
    AGENT_PROVIDERS_KEY = "agent.providers"

    # The settings registry: every known key and its ENV override. The one
    # list `dev config` reads (never a duplicated copy that can drift) —
    # a new setting joins here and the command picks it up for free.
    KNOWN_KEYS = T.let(
      {
        "plans_repo" => "DEV_PLANS_REPO",
        "knowledge_repo" => "DEV_KNOWLEDGE_REPO",
        "deployment_formula" => "DEV_DEPLOYMENT_FORMULA",
        "container_engine" => "DEV_CONTAINER_ENGINE",
        "engine_resources" => "DEV_ENGINE_RESOURCES",
        "default_org" => "DEV_DEFAULT_ORG",
        LIFECYCLE_RUNNER_KEY => "DEV_LIFECYCLE_RUNNER",
        PLAN_RUNNER_KEY => "DEV_PLAN_RUNNER",
        PLAN_DRIVER_RUNNER_KEY => "DEV_PLAN_DRIVER_RUNNER",
        PLAN_DRIVER_KEY => "DEV_PLAN_DRIVER",
        PLAN_JOBS_KEY => "DEV_PLAN_JOBS",
        PLAN_WATCH_TICK_KEY => "DEV_PLAN_WATCH_TICK",
        PLAN_SPLIT_HOLD_KEY => "DEV_PLAN_SPLIT_HOLD",
        AGENT_PROVIDER_KEY => "DEV_AGENT_PROVIDER",
        AGENT_DEFAULT_MODEL_KEY => "DEV_AGENT_MODELS_DEFAULT",
      }.freeze,
      T::Hash[String, String],
    )

    # The known keys nothing reads anymore, each with why: set in any
    # layer, one is reported (#unused_aliases), never honoured.
    DEPRECATED_KEYS = T.let(
      {
        PLAN_DRIVER_RUNNER_KEY => "a sub-plan is derived from its nodes and never started (plans#139), so no driver is dispatched to any pool",
      }.freeze,
      T::Hash[String, String],
    )

    # @return [String] path of the user config file (layer 2)
    sig { returns(String) }
    attr_reader :config_path

    # The system layer's location (layer 3); nil on brewless machines. Its
    # directory is also where a deployment ships the org Brewfile, so the
    # host converge reads this to find both.
    #
    # @return [String, nil]
    sig { returns(T.nilable(String)) }
    attr_reader :system_config_path

    # @param config_path [String, nil] user file override for tests;
    #   defaults to the XDG config location
    # @param system_config_path [String, nil] system file override for
    #   tests; defaults to the Homebrew prefix's etc/dev/config.yml
    sig { params(config_path: T.nilable(String), system_config_path: T.nilable(String)).void }
    def initialize(config_path: nil, system_config_path: nil)
      @config_path = T.let(config_path || default_config_path, String)
      @system_config_path = T.let(system_config_path || default_system_config_path, T.nilable(String))
    end

    # @return [String] "owner/repo" of the org-wide plans repo
    # @raise [MissingSettingError] when unset in every layer
    sig { returns(String) }
    def plans_repo
      lookup("plans_repo").first ||
        raise(MissingSettingError,
          "no org plans repo configured — add `plans_repo: <owner>/<repo>` " \
          "to #{@config_path} (or set DEV_PLANS_REPO).")
    end

    # The org knowledge repo the machine cache syncs from. Unset is a
    # supported state, not an error: machines without the setting have no
    # org learnings sync.
    #
    # @return [String, nil] "owner/repo" (or any git-clonable URL), or nil
    sig { returns(T.nilable(String)) }
    def knowledge_repo
      lookup("knowledge_repo").first
    end

    # The brew formula the `dev up` self-update upgrades — the org
    # deployment's own name, shipped in the config.yml it installs. Unset is
    # a supported state: no deployment to self-update (tapless individuals
    # fall back to dev-core, source checkouts skip entirely).
    #
    # @return [String, nil] e.g. "d3mlabs/d3mlabs/dev", or nil
    sig { returns(T.nilable(String)) }
    def deployment_formula
      lookup("deployment_formula").first
    end

    # The per-user container engine record ("docker" or "colima"), written at
    # provisioning time (e.g. the agent user's colima, by `dev runner
    # register`'s bootstrap). Resolution reads the invoking user's own config,
    # so nothing crosses the sudo boundary. Unset is the normal state: the
    # host OS's engine (see Dev::ContainerEngine.resolve).
    #
    # @return [String, nil] engine name, or nil for the default
    sig { returns(T.nilable(String)) }
    def container_engine
      lookup("container_engine").first
    end

    # The GitHub org a bare `dev clone <repo>` expands under. Unset is a
    # supported state: bare targets then require an explicit <org>/<repo> —
    # dev is public and hardcodes no org.
    #
    # @return [String, nil] the org name, or nil
    sig { returns(T.nilable(String)) }
    def default_org
      lookup("default_org").first
    end

    # The runner label a lifecycle verb leaving this machine goes to by
    # default — a standing `--runner`. Unset is the normal
    # state: the repo's enrolled runner.
    #
    # @return [String, nil] the label, or nil
    sig { returns(T.nilable(String)) }
    def lifecycle_runner
      lookup(LIFECYCLE_RUNNER_KEY).first
    end

    # The runner label `dev plan build` dispatches a node's pass to. A
    # dispatched build has nowhere to go without one, so unset is a
    # refusal that names the local way round.
    #
    # @return [String] the label
    # @raise [MissingSettingError] when unset in every layer
    sig { returns(String) }
    def plan_runner
      required_runner(PLAN_RUNNER_KEY)
    end

    # The login a plan driver on this machine drives as, as declared.
    # Unset is a supported state: the driver's token stands in, where it
    # can (Dev::Plan::DriverIdentity.resolve) — so the layers alone are
    # read here, and what unset means is the driver's to say.
    #
    # @return [String, nil] the login, or nil
    sig { returns(T.nilable(String)) }
    def plan_driver
      lookup(PLAN_DRIVER_KEY).first
    end

    # The retired keys set in some layer, each as a report: what `dev
    # config list` annotates and a verb that once read the key says. An
    # unset retired key is nothing to say.
    #
    # @return [Array<UnusedAlias>] in DEPRECATED_KEYS order
    sig { returns(T::Array[UnusedAlias]) }
    def unused_aliases
      DEPRECATED_KEYS.filter_map do |key, reason|
        value, source = lookup(key)
        UnusedAlias.new(key: key, env: KNOWN_KEYS.fetch(key), value: value, source: source, reason: reason) if value
      end
    end

    # How many node passes `dev plan build --local` runs at once on this
    # machine. Unset is the normal state: no cap, every ready node runs
    # (plans#104, *the driver is readiness-driven; waves are not a
    # concept*). A value that is not a positive count is refused here,
    # at load, naming the key and the value.
    #
    # @return [Integer, nil] the cap, or nil for none
    # @raise [InvalidSettingError] when set to anything but a positive count
    sig { returns(T.nilable(Integer)) }
    def plan_jobs
      value, source = lookup(PLAN_JOBS_KEY)
      return nil if value.nil?

      positive_count(PLAN_JOBS_KEY, value, source)
    end

    # The seconds a watching `dev plan build` driver on this machine waits
    # on its executor before it derives the plan again, while something
    # moves — the normal tick pacing stretches from and returns to.
    # Unset is the normal state: DEFAULT_PLAN_WATCH_TICK. A value that is
    # not a positive count is refused here, at load, naming the key and
    # the value, as `plan.jobs` is.
    #
    # @return [Integer] the tick, in seconds
    # @raise [InvalidSettingError] when set to anything but a positive count
    sig { returns(Integer) }
    def plan_watch_tick
      value, source = lookup(PLAN_WATCH_TICK_KEY)
      return DEFAULT_PLAN_WATCH_TICK if value.nil?

      positive_count(PLAN_WATCH_TICK_KEY, value, source, of: "seconds")
    end

    # Whether `dev plan split --apply` holds an unheld plan before it
    # creates the plan's nodes. Unset is the normal state: it does. A
    # value that is neither `true` nor `false` is refused here, at load,
    # naming the key and the value, as `plan.jobs` is.
    #
    # @return [Boolean]
    # @raise [InvalidSettingError] when set to anything but `true` or `false`
    sig { returns(T::Boolean) }
    def plan_split_hold
      value, source = lookup(PLAN_SPLIT_HOLD_KEY)
      return true if value.nil?

      flag(PLAN_SPLIT_HOLD_KEY, value, source)
    end

    # The ACP agent `dev agent run` drives, by catalogue name. Unset is a
    # supported state: no agent to run, and the verb says so.
    #
    # @return [String, nil] the catalogue name, or nil
    sig { returns(T.nilable(String)) }
    def agent_provider
      lookup(AGENT_PROVIDER_KEY).first
    end

    # The provider the deployment names — the system layer's value alone,
    # whatever ENV or the user file say. What tells a laptop its provider
    # differs from the org's, so the org's `agent.models.default` (a model
    # of the org's provider) is not forced onto another agent.
    #
    # @return [String, nil]
    sig { returns(T.nilable(String)) }
    def deployment_agent_provider
      present(load_yaml(@system_config_path)[AGENT_PROVIDER_KEY])
    end

    # Custom catalogue rows (`agent.providers:`), the user file's over the
    # system file's by name — the raw rows, which Dev::Agent::Catalogue
    # coerces. Empty when neither layer declares any.
    #
    # @return [Hash{String => Object}]
    sig { returns(T::Hash[String, T.untyped]) }
    def agent_providers
      system_rows = mapping_at(load_yaml(@system_config_path)[AGENT_PROVIDERS_KEY])
      system_rows.merge(mapping_at(load_yaml(@config_path)[AGENT_PROVIDERS_KEY]))
    end

    # How an engine below a repo's `engine:` hint is treated
    # (see Dev::EngineResourcesCheck). Unset means `enforce`.
    #
    # @return [String] one of ENGINE_RESOURCES_MODES
    # @raise [InvalidSettingError] when set to anything else
    sig { returns(String) }
    def engine_resources
      value, source = lookup("engine_resources")
      return "enforce" if value.nil?
      return value if ENGINE_RESOURCES_MODES.include?(value)

      raise InvalidSettingError,
        "engine_resources is `#{value}` (from #{source}); it must be one of: " \
        "#{ENGINE_RESOURCES_MODES.join(', ')}."
    end

    # Resolve a known key together with the layer it came from: ENV → user
    # file → system file, empty strings counting as unset at every layer.
    # The one resolution path — the typed getters and the `dev config` view
    # (gitconfig --show-origin style) both read through here, so they can
    # never disagree.
    #
    # @param key [String] a KNOWN_KEYS key
    # @return [Array(String, Symbol), Array(nil, Symbol)] value and source
    #   layer: :env, :user, :system, or :unset (value nil)
    sig { params(key: String).returns([T.nilable(String), Symbol]) }
    def lookup(key)
      env_value = present(ENV[KNOWN_KEYS.fetch(key)])
      return [env_value, :env] if env_value

      user_value = present(load_yaml(@config_path)[key])
      return [user_value, :user] if user_value

      system_value = present(load_yaml(@system_config_path)[key])
      return [system_value, :system] if system_value

      [nil, :unset]
    end

    # Write a known key into the user file (layer 2), creating it if
    # missing and preserving its other keys. String-keyed, string-valued
    # dump only — the file stays hand-readable plain YAML.
    #
    # @param key [String] a KNOWN_KEYS key
    # @param value [String]
    # @return [void]
    sig { params(key: String, value: String).void }
    def set(key, value)
      KNOWN_KEYS.fetch(key)
      FileUtils.mkdir_p(File.dirname(@config_path))
      File.write(@config_path, YAML.dump(load_yaml(@config_path).merge(key => value.to_s)))
    end

    private

    # @param key [String] the plan runner key
    # @return [String] the label
    # @raise [MissingSettingError] when unset in every layer, naming the key and the local way round
    sig { params(key: String).returns(String) }
    def required_runner(key)
      lookup(key).first ||
        raise(MissingSettingError,
          "no runner label configured for `#{key}` — the deployment sets it, or add `#{key}: <label>` " \
          "to #{@config_path} (or set #{KNOWN_KEYS.fetch(key)}); `dev plan build --local` runs without one.")
    end

    # A key whose value is a positive count — `plan.jobs`, `plan.watch_tick`
    # — read as one, or refused naming the key, the value and its layer.
    #
    # @param key [String] the KNOWN_KEYS key, for the message
    # @param value [String] the value a layer set, as #lookup returned it
    # @param source [Symbol] the layer it came from
    # @param of [String, nil] the count's unit, for the message (`seconds`)
    # @return [Integer] the count
    # @raise [InvalidSettingError] when the value is not a positive integer
    sig { params(key: String, value: String, source: Symbol, of: T.nilable(String)).returns(Integer) }
    def positive_count(key, value, source, of: nil)
      count = T.let(Integer(value, exception: false), T.nilable(Integer))
      return count if count&.positive?

      unit = of ? " of #{of}" : ""
      raise InvalidSettingError, "#{key} is `#{value}` (from #{source}); it must be a positive count#{unit}."
    end

    # A key whose value is a flag — `plan.split_hold` — read as one, or
    # refused naming the key, the value and its layer.
    #
    # @param key [String] the KNOWN_KEYS key, for the message
    # @param value [String] the value a layer set, as #lookup returned it
    # @param source [Symbol] the layer it came from
    # @return [Boolean]
    # @raise [InvalidSettingError] when the value is neither `true` nor `false`
    sig { params(key: String, value: String, source: Symbol).returns(T::Boolean) }
    def flag(key, value, source)
      return value == "true" if FLAG_VALUES.include?(value)

      raise InvalidSettingError, "#{key} is `#{value}` (from #{source}); it must be `true` or `false`."
    end

    # @param value [String, nil] a layer's value, as YAML or ENV holds it —
    #   a YAML `false` is a value a flag-valued key was set to, not an unset
    # @return [String, nil] the value, with empty strings counting as unset
    sig { params(value: T.untyped).returns(T.nilable(String)) }
    def present(value)
      return nil if value.nil?

      text = value.to_s
      text.empty? ? nil : text
    end

    # @param value [Object] a layer's value for a mapping-valued key
    # @return [Hash{String => Object}] the mapping, string-keyed; empty for anything else
    sig { params(value: T.untyped).returns(T::Hash[String, T.untyped]) }
    def mapping_at(value)
      value.is_a?(Hash) ? value.transform_keys(&:to_s) : {}
    end

    # @return [String]
    sig { returns(String) }
    def default_config_path
      config_home = ENV.fetch("XDG_CONFIG_HOME", File.join(Dir.home, ".config"))
      File.join(config_home, "dev", "config.yml")
    end

    # The system layer an org deployment formula installs into the Homebrew
    # prefix (pkgetc); nil (an empty layer) on a machine without brew.
    #
    # @return [String, nil]
    sig { returns(T.nilable(String)) }
    def default_system_config_path
      prefix = Settings.brew_prefix
      prefix && File.join(prefix, "etc", "dev", "config.yml")
    end

    # Where Homebrew installs on supported hosts: Apple Silicon, Intel mac,
    # Linuxbrew.
    STANDARD_BREW_PREFIXES = T.let(%w[/opt/homebrew /usr/local /home/linuxbrew/.linuxbrew].freeze, T::Array[String])

    class << self
      extend T::Sig

      # The machine's Homebrew prefix — the one resolution every brew-facing
      # part of dev shares. In order: HOMEBREW_PREFIX when set (the
      # override); the prefix whose Cellar holds dev's own keg (installed
      # dev); the standard prefix whose `bin/brew` is there (a source
      # checkout on a machine with brew); nil on a machine without brew.
      #
      # Never a guess at the environment: a job without a login shell
      # exports no HOMEBREW_PREFIX, and a probe for a prefix that merely
      # *exists* found `/usr/local` on every Linux host whether or not brew
      # was there — brew's presence is `<prefix>/bin/brew`.
      #
      # @param root [String] dev's root (injectable for tests)
      # @param standard_prefixes [Array<String>] where brew may be installed,
      #   in discovery order (injectable for tests)
      # @return [String, nil]
      sig { params(root: String, standard_prefixes: T::Array[String]).returns(T.nilable(String)) }
      def brew_prefix(root: Dev::Version::ROOT, standard_prefixes: STANDARD_BREW_PREFIXES)
        override = ENV["HOMEBREW_PREFIX"]
        return override if override && !override.empty?

        keg_prefix(root) || standard_prefixes.find { |prefix| File.executable?(File.join(prefix, "bin", "brew")) }
      end

      private

      # The prefix dev's keg is installed under: a brew keg puts dev's root at
      # `<prefix>/Cellar/<formula>/<version>/libexec/<target>`, so the Cellar is
      # the root's fourth ancestor and the prefix the Cellar's parent. The
      # root is read through its realpath so brew's `opt/<formula>` link
      # resolves into the Cellar too. nil for a root of any other shape — a
      # source checkout.
      #
      # @param root [String] dev's root
      # @return [String, nil]
      sig { params(root: String).returns(T.nilable(String)) }
      def keg_prefix(root)
        libexec = Pathname(File.realpath(root)).parent
        version = libexec.parent
        formula = version.parent
        cellar = formula.parent
        cellar.basename.to_s == "Cellar" ? cellar.parent.to_s : nil
      end
    end

    # @param path [String, nil]
    # @return [Hash]
    sig { params(path: T.nilable(String)).returns(T::Hash[String, T.untyped]) }
    def load_yaml(path)
      return {} unless path && File.exist?(path)

      YAML.safe_load(File.read(path)) || {}
    end
  end
end
