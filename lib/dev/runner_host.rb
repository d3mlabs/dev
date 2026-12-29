# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/agent/accessor"
require "dev/agent/installation"
require "dev/agent/provider"

require "dev/deps/dependency"
require "dev/deps/lockfile_store"
require "dev/engine_provisioner"
require "dev/engine_resources"
require "dev/fleet/host_record"
require "dev/host_probe_guard"
require "dev/host_reach"
require "dev/job_identity"
require "dev/job_identity/darwin"
require "dev/job_identity/in_container"
require "dev/job_identity/linux"
require "dev/linux_data_root_provisioner"
require "dev/operator_edge"
require "dev/runner_discovery"
require "dev/runner_role"
require "dev/runner_user"
require "dev/settings"
require "dev/slot_registration"
require "dev/ui"
require "dev/wsl_runner_host"

module Dev
  # The machine as a runner host, converged: the one implementation behind
  # `dev runner up`, and `dev runner register`'s first step. What it
  # converges is every host fact `dev runner status --check` reads — the
  # facts a job inspects and refuses to be quiet about, which only the
  # operator repairs (root-owned state is never rewritten by a job):
  #
  # - the **engine** this host builds in, when the checkout pins an image
  #   (EngineProvisioner, `dev up`'s own step, sized from the checkout's
  #   `engine:` hint) — first, since a job identity's engine step assumes
  #   one exists;
  # - the Linux **host rule** (RunnerUser): the shared data root, the runner
  #   user, its gh login, and — with a checkout — what that login can read
  #   of the lock (HostReach), framed as `Host rule (<user>)`; on a host
  #   that joined a fleet (Fleet::HostRecord), the operator's sudoers edge
  #   the fleet's deploy performs `apply` through (OperatorEdge, dev#1208);
  # - the **WSL runner host** (WslRunnerHost) inside a WSL2 distro: the
  #   logon keepalive, systemd, `.wslconfig`; a change that needs the distro
  #   restarted stops here, naming the restart;
  # - each **job identity** (JobIdentity) a role at hand declares — the
  #   checkout's declarations, and the identity each enrolled slot's record
  #   names (SlotRegistration) — framed as `Job identity (<user>)`, with its
  #   own engine where the checkout pins an image;
  # - the **agent CLI** (Agent::Installation) when the confined identity is
  #   among them: the configured provider's `install:` row, run as the
  #   prefix owner — the one agent CLI dev installs anywhere (dev#1073).
  #
  # Every step is idempotent and safe under load: user and group writes
  # take effect at next login, the sudoers drop-in is an atomic replace
  # after `visudo -c`, the data root is asserted on Linux and re-grouped
  # file by file on a Mac, brew writes take brew's lock. Nothing here
  # touches a slot: an enrollment's `_work` grant and service environment
  # are register's, per slot, after the ceremony (JobIdentity#after_enroll!).
  #
  # The seams a host probe would otherwise read at construction — the
  # runner user, the data root step, the WSL side — are the composition
  # root's to hand in with this host's OS, and tests' to fake.
  class RunnerHost
    extend T::Sig

    # The checkout `up` runs in, as the host facts read it: its root (the
    # lock the runner user's reach is checked over), its `engine:` hint,
    # and whether its lock pins an image (the engine step runs, and on
    # Linux a job identity is the project's container).
    class Checkout < T::Struct
      const :root, Pathname
      const :engine, T.nilable(EngineResources::Hint)
      const :containerized, T::Boolean
    end

    # What a converge leaves: the host rule's user (nil off Linux), and
    # each job identity converged, by its user — register asks it for the
    # registered role's, whose per-slot steps follow the ceremony.
    class Converged < T::Struct
      const :runner_user, T.nilable(RunnerUser)
      const :identities, T::Hash[String, JobIdentity]
    end

    # The host rule: the runner user for this host (nil off Linux), as the
    # host resolves it, speaking on the Ui.
    RunnerUserFactory = T.type_alias { T.proc.params(ui: Ui).returns(T.nilable(RunnerUser)) }

    # Builds the job identity for a user on this host: spawned from the
    # host rule's runner user (nil on a Mac, where the operator is),
    # speaking on the Ui, for a checkout that pins an image or not (on
    # Linux the latter picks the in-container adapter).
    IdentityFactory = T.type_alias do
      T.proc.params(user: String, runner_user: T.nilable(String), ui: Ui, container: T::Boolean).returns(JobIdentity)
    end

    # The checkout's lock, as the reach check reads it.
    PinsReader = T.type_alias { T.proc.params(root: Pathname).returns(T::Array[Deps::Dependency]) }

    # The reach check for an identity.
    ReachFactory = T.type_alias { T.proc.params(identity: RunnerUser).returns(HostReach) }

    # The agent provider the layers configure, nil on an unconfigured host.
    AgentProviderReader = T.type_alias { T.proc.returns(T.nilable(Agent::Provider)) }

    # The agent CLI's installation over a PATH: the runner user's where
    # there is one (what the jobs see), else this process's.
    AgentInstallationFactory = T.type_alias { T.proc.params(path: T.nilable(String)).returns(Agent::Installation) }

    # The operator's sudoers edge over the host rule's user (Linux).
    OperatorEdgeFactory = T.type_alias { T.proc.params(runner_user: RunnerUser).returns(OperatorEdge) }

    class << self
      extend T::Sig

      # The job identities a checkout's `runner_roles:` declare — the
      # confined identity (RunnerRole::Confinement::USER) when a declaration
      # is confined; a reference names its declaring project's, read there
      # by the verb that enrolls it (register), and the slots it enrolled
      # record it (#converge! reads the records).
      #
      # @param entries [Hash{String => Dev::RunnerRole::Entry}] the checkout's roles, declared or referenced
      # @return [Array<String>]
      sig { params(entries: T::Hash[String, RunnerRole::Entry]).returns(T::Array[String]) }
      def declared_identities(entries)
        entries.values.grep(RunnerRole::Declaration).filter_map { |declaration| declaration.confinement.user }.uniq
      end
    end

    # @param ui [Ui] where the convergence is told: a frame per identity, the steps within
    # @param runner_user_factory [RunnerUserFactory]
    # @param identity_factory [IdentityFactory]
    # @param engine_provisioner [Dev::EngineProvisioner] `dev up`'s engine step
    # @param data_root_provisioner [Dev::LinuxDataRootProvisioner, nil] the shared data root the runner user joins; nil off Linux
    # @param wsl_runner_host [Dev::WslRunnerHost, nil] the Windows side a WSL runner needs; nil off WSL
    # @param discovery [Dev::RunnerDiscovery] this host's enrollments, whose records name their job identities
    # @param pins_reader [PinsReader]
    # @param reach_factory [ReachFactory]
    # @param agent_provider [AgentProviderReader] the configured agent provider; by default
    #   Agent::Accessor#configured_provider over this machine's settings layers (a host probe
    #   — refused under the test harness, HostProbeGuard: the answer differs per machine)
    # @param agent_installation_factory [AgentInstallationFactory] the agent CLI's installation over a PATH
    # @param host_records [Dev::Fleet::HostRecord::Store] the fleets this host joined: with any, the
    #   operator's edge is part of the host rule
    # @param operator_edge_factory [OperatorEdgeFactory] the operator's edge over the host rule's user
    sig do
      params(
        ui: Ui,
        runner_user_factory: RunnerUserFactory,
        identity_factory: IdentityFactory,
        engine_provisioner: EngineProvisioner,
        data_root_provisioner: T.nilable(LinuxDataRootProvisioner),
        wsl_runner_host: T.nilable(WslRunnerHost),
        discovery: RunnerDiscovery,
        pins_reader: PinsReader,
        reach_factory: ReachFactory,
        agent_provider: AgentProviderReader,
        agent_installation_factory: AgentInstallationFactory,
        host_records: Fleet::HostRecord::Store,
        operator_edge_factory: OperatorEdgeFactory,
      ).void
    end
    def initialize(
      ui:,
      runner_user_factory: ->(user_ui) { RunnerUser.for_host(ui: user_ui) },
      identity_factory: ->(user, runner_user, identity_ui, container) {
        JobIdentity.for_host(user: user, runner_user: runner_user, ui: identity_ui, containerized: container)
      },
      engine_provisioner: EngineProvisioner.new,
      data_root_provisioner: LinuxDataRootProvisioner.for_host,
      wsl_runner_host: WslRunnerHost.for_host,
      discovery: RunnerDiscovery.new,
      pins_reader: ->(root) { Deps::LockfileStore.new(dir: root).read.pins },
      reach_factory: ->(identity) { HostReach.new(identity: identity) },
      agent_provider: -> {
        HostProbeGuard.probe("the settings' #{Settings::AGENT_PROVIDER_KEY}", inject: "agent_provider:") { Agent::Accessor.new.configured_provider }
      },
      agent_installation_factory: ->(path) { path ? Agent::Installation.new(path: path) : Agent::Installation.new },
      host_records: Fleet::HostRecord::Store.new,
      operator_edge_factory: ->(runner_user) {
        OperatorEdge.new(operator: runner_user.operator, runner_user: runner_user.name, homes: [Dir.home, runner_user.home])
      }
    )
      @ui = ui
      @runner_user_factory = runner_user_factory
      @identity_factory = identity_factory
      @engine_provisioner = engine_provisioner
      @data_root_provisioner = data_root_provisioner
      @wsl_runner_host = wsl_runner_host
      @discovery = discovery
      @pins_reader = pins_reader
      @reach_factory = reach_factory
      @agent_provider = agent_provider
      @agent_installation_factory = agent_installation_factory
      @host_records = host_records
      @operator_edge_factory = operator_edge_factory
    end

    # Converge the host, in the order the facts depend on each other: the
    # engine; the host rule (its sudo work opens the session the later
    # root writes ride; its gh login gates everything after); the WSL
    # runner host (a host that goes down at the next reboot is not one to
    # converge identities on); then each job identity, spawned from the
    # runner user's service.
    #
    # @param checkout [Checkout, nil] the enclosing checkout; nil outside one
    # @param job_identities [Array<String>] the users the roles at hand declare; the
    #   enrolled slots' records add theirs
    # @return [Converged]
    # @raise [RunnerUser::GhLoginRequiredError] the runner user has no gh login and none could be asked for
    # @raise [HostReach::UnreachableError] the runner user cannot read the checkout's lock
    # @raise [WslRunnerHost::InteropRequiredError, WslRunnerHost::RestartRequiredError] the Windows side
    # @raise [JobIdentity::StepFailedError] an identity's admin step failed
    # @raise [Agent::Installation::InstallFailedError] the agent CLI's install line failed
    # @raise [Agent::Catalogue::UnknownProviderError, Agent::Provider::MalformedProviderError] the configured provider is no catalogue row
    sig { params(checkout: T.nilable(Checkout), job_identities: T::Array[String]).returns(Converged) }
    def converge!(checkout:, job_identities:)
      container = checkout&.containerized || false
      engine = checkout&.engine
      @engine_provisioner.provision!(resources: engine) if container

      runner_user = @runner_user_factory.call(@ui)
      converge_host_rule!(runner_user, checkout) if runner_user
      @wsl_runner_host&.converge!(resources: engine)

      identities = (job_identities + recorded_identities(runner_user)).uniq.to_h do |user|
        [user, converge_identity!(user, runner_user: runner_user, container: container, engine: engine)]
      end
      converge_agent_cli!(runner_user) if identities.key?(RunnerRole::Confinement::USER)
      Converged.new(runner_user: runner_user, identities: identities)
    end

    private

    # The agent role's CLI: the configured provider's `install:` row, run
    # as the prefix owner (Agent::Installation), framed. A host with no
    # `agent.provider` says so and installs nothing — `dev agent run` there
    # refuses until one is configured.
    #
    # @param runner_user [Dev::RunnerUser, nil] the prefix owner on a Linux host; nil on a Mac
    # @return [void]
    # @raise [Agent::Installation::InstallFailedError]
    sig { params(runner_user: T.nilable(RunnerUser)).void }
    def converge_agent_cli!(runner_user)
      @ui.frame("Agent CLI (#{RunnerRole::Confinement::USER})") do
        provider = @agent_provider.call
        if provider
          @agent_installation_factory.call(runner_user&.path).converge!(provider, ui: @ui, runner_user: runner_user)
        else
          @ui.note("{{i}} no #{Settings::AGENT_PROVIDER_KEY} configured — no agent CLI to install")
        end
      end
    end

    # The Linux host rule, framed: the data root the runner user joins,
    # the user itself, its gh login, on a host that joined a fleet the
    # operator's edge (the fleet's `apply` runs this very convergence
    # from a service, dev#1208), and — with a checkout — what that login
    # can read of the lock, checked now rather than discovered by a red
    # run (HostReach).
    #
    # @param runner_user [Dev::RunnerUser]
    # @param checkout [Checkout, nil]
    sig { params(runner_user: RunnerUser, checkout: T.nilable(Checkout)).void }
    def converge_host_rule!(runner_user, checkout)
      @ui.frame("Host rule (#{runner_user.name})") do
        @data_root_provisioner&.provision!(ui: @ui)
        runner_user.converge!
        runner_user.ensure_gh_authenticated!
        @operator_edge_factory.call(runner_user).ensure!(ui: @ui) unless @host_records.all.empty?
        @reach_factory.call(runner_user).check!(@pins_reader.call(checkout.root)) if checkout
      end
    end

    # The confined identity, when any of this host's enrolled slots
    # records one (SlotRegistration#confined_as): what `--check` holds the
    # host against with no declaration at hand, so `up` from any directory
    # converges it. The identity is one name on every host
    # (RunnerRole::Confinement::USER); a record naming another is the
    # slot's drift, which status reports and register rewrites, not a
    # user to converge. The runner user's home is where the rule puts
    # enrollments; the operator's is where the ones from before it are.
    #
    # @param runner_user [Dev::RunnerUser, nil]
    # @return [Array<String>]
    sig { params(runner_user: T.nilable(RunnerUser)).returns(T::Array[String]) }
    def recorded_identities(runner_user)
      discovery = runner_user ? @discovery.also_under(runner_user.home) : @discovery
      confined = discovery.enrollments.any? { |enrollment| SlotRegistration.read(enrollment.dir)&.confined_as }
      confined ? [RunnerRole::Confinement::USER] : []
    end

    # One job identity, framed and converged: the user, the group, the
    # sudoers edge, the data root, brew's locks, the tap — and its own
    # engine where the checkout pins an image, sized from the hint. Which
    # adapter that is depends on the container fact too: on Linux an
    # image-built checkout's identity is the project's container, with no
    # user and no edge to converge (JobIdentity.for_host).
    #
    # @param user [String]
    # @param runner_user [Dev::RunnerUser, nil] the host rule's user; nil on a Mac
    # @param container [Boolean] whether the checkout's lock pins an image
    # @param engine [Dev::EngineResources::Hint, nil] the checkout's engine hint
    # @return [Dev::JobIdentity]
    sig do
      params(user: String, runner_user: T.nilable(RunnerUser), container: T::Boolean, engine: T.nilable(EngineResources::Hint))
        .returns(JobIdentity)
    end
    def converge_identity!(user, runner_user:, container:, engine:)
      identity = @identity_factory.call(user, runner_user&.name, @ui, container)
      @ui.frame("Job identity (#{user})") do
        identity.converge!
        identity.ensure_engine!(cpus: engine&.cpus, memory_gib: engine&.memory_gib, disk_gib: engine&.disk_gib) if container
      end
      identity
    end
  end
end
