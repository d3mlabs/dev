# typed: strict
# frozen_string_literal: true

require "dev/cli/command"
require "dev/cli/role_address_loader"
require "dev/data_root"
require "dev/deps/lockfile_store"
require "dev/job_identity"
require "dev/runner_host"
require "dev/runner_role"
require "dev/runner_user"
require "dev/ui"
require "dev/wsl_conf"
require "dev/wsl_keepalive_task"

module Dev
  module Cli
    module Builtins
      # `dev runner up` — converge this machine as a runner host
      # (Dev::RunnerHost): the engine the checkout pins, the Linux host
      # rule, the WSL side, and the confined identity when a role at hand
      # is confined (RunnerRole::Confinement::USER, one name on every host).
      # The operator's verb, root-owned and rare: `dev runner register` runs
      # it as its first step, and `dev runner status --check`, red on a host
      # fact in a job, names it as the remedy — a job rewrites no host state.
      # Idempotent and headless; what it must ask for (the runner user's gh
      # login, a WSL restart) stops it with the command instead.
      #
      # Which identities are at hand: the enclosing checkout's declarations,
      # the roles it references (read at the addresses they alias, at the
      # series the lock pins each declaring project at), and the identity each enrolled slot's record
      # names — so `up` from any directory re-converges what `--check` holds
      # the host against. A leaf of the `runner` group, with no flags: the
      # host's facts are the checkout's and the enrollments', and the
      # runner user is the rule's (RunnerUser).
      class RunnerUpCommand < BuiltinCommand
        extend T::Sig

        # Builds the host convergence, speaking on the Ui; injected for tests.
        RunnerHostFactory = T.type_alias { T.proc.params(ui: Ui).returns(Dev::RunnerHost) }

        # The checkout's lock, as a reference is resolved over it; injected for tests.
        PinsReader = T.type_alias { T.proc.params(root: Pathname).returns(T::Array[Dev::Deps::Dependency]) }

        # @param runner_host_factory [RunnerHostFactory]
        # @param runner_user_factory [Dev::RunnerHost::RunnerUserFactory] the host rule, read here only to spell the usage
        # @param role_address_loader [RoleAddressLoader] reads a referenced role's declaration at its address
        # @param pins_reader [PinsReader]
        sig do
          params(
            runner_host_factory: RunnerHostFactory,
            runner_user_factory: Dev::RunnerHost::RunnerUserFactory,
            role_address_loader: RoleAddressLoader,
            pins_reader: PinsReader,
          ).void
        end
        def initialize(
          runner_host_factory: ->(ui) { Dev::RunnerHost.new(ui: ui) },
          runner_user_factory: ->(ui) { Dev::RunnerUser.for_host(ui: ui) },
          role_address_loader: RoleAddressLoader.new,
          pins_reader: ->(root) { Dev::Deps::LockfileStore.new(dir: root).read.pins }
        )
          super()
          @runner_host_factory = runner_host_factory
          @runner_user_factory = runner_user_factory
          @role_address_loader = role_address_loader
          @pins_reader = pins_reader
        end

        # The summary line, then what the operator needs at the prompt: each
        # host fact converged, the Linux runner-user rule, the one login
        # command, the WSL restart. The by-hand commands spell the runner
        # user as this host resolves it (RunnerUser.for_host); off Linux the
        # rule's default stands in. The user is named here, never converged.
        sig { override.returns(String) }
        def desc
          usage_ui = NoUi.new(out: $stdout)
          runner_user = @runner_user_factory.call(usage_ui) ||
            Dev::RunnerUser.new(name: Dev::RunnerUser::DEFAULT_NAME, ui: usage_ui)
          <<~DESC
            Converge this machine as a runner host: engine, host rule, WSL side, job identities

            The operator's verb, run as yourself with sudo at hand: root-owned state, rare,
            idempotent and headless. `dev runner register` runs it as its first step, so a
            host it already converged has nothing left for register to refuse; `dev runner
            status --check`, red on a host fact in a job's log, names it as the remedy —
            nothing in a job rewrites host state. In order:

              engine          the engine this host builds in, when the checkout's lock pins
                              an image: `dev up`'s own step, sized from the checkout's
                              `engine:` hint.
              host rule       Linux: the shared data root (#{DataRoot::LINUX_ROOT}, group #{DataRoot::GROUP}), the
                              runner user, its gh login, and what that login can read of
                              the checkout's lock.
              WSL side        inside a WSL2 distro: the logon keepalive task, systemd in
                              #{WslConf::PATH}, .wslconfig sized for the hint.
              job identities  the confined identity, `#{RunnerRole::Confinement::USER}`, when a role at hand
                              declares `confined: true`: the checkout's roles (declared, or
                              referenced from another project and read there at the series
                              the lock pins it at) and the identity each enrolled slot's
                              record names, so `up` from any directory converges what
                              --check holds the host against.

            On Linux the runner user is `#{Dev::RunnerUser::DEFAULT_NAME}` by rule: created if absent, in
            docker and #{DataRoot::GROUP}, no password, no sudo; its commands and every job run on the
            host PATH (brew's bin and sbin, then the system's — nothing of yours), and
            Homebrew's shellenv lands in #{Dev::RunnerUser::PROFILE_D} so `sudo -iu` shells
            find gh. Jobs upgrade dev through brew, and brew is single-owner, so
            brew's prefix is the runner user's: up hands it over (one chown, announced)
            when someone else owns it; a package by hand on the host is then
            `sudo -iu #{runner_user.name} brew ...`. Nothing records the name: a host whose prefix
            belongs to a user other than you is a host already handed over, and up,
            register, status and this text read its runner user from the prefix (here: #{runner_user.name}).
            Your own `dev up` in a checkout there skips the host half (dev's self-update,
            the org Brewfile — the jobs converge it; by hand, `#{runner_user.host_up_command}`
            outside any checkout) and converges the checkout's pins through the runner
            user's brew, asking your password once (`sudo -u #{runner_user.name}`; no sudoers line is
            written for it).
            Brew loads nothing from a tap its user has not trusted, and trust is per
            user, so up also has the runner user trust the deployment's tap
            (`brew trust --tap <tap>`, as that user) — and you, as yourself, since your
            `dev up` reads the tap's formulae as you.
            The runner user must be logged in to gh — the machine user's token,
            #{Dev::RunnerUser.token_hint}
            (repo: the private fetches, under two owners; read:org: gh's own gate;
            read:packages: the same login pulls from ghcr) — and up asks for it, input
            hidden, the first time; headless it prints the command instead and stops:
              #{runner_user.login_command}
            On macOS there is no host rule: the enrollment is yours (a per-user
            LaunchAgent), and a job identity is the second identity there, its own brew
            user — up has it trust the deployment's tap the same way.

            Inside a WSL2 distro, up converges what a runner there needs to survive a
            reboot: WSL stops a distro ~20 s after its last client session ends, and the
            runner's systemd service is not a session, so a Task Scheduler task at log on
            (`Start-WSL-<distro>-Runner`) holds one open —
            `#{WslKeepaliveTask::EXECUTE} --headless wsl.exe -d <distro> -u root -- sleep infinity`, no time
            limit, one instance; systemd is enabled in #{WslConf::PATH}; and .wslconfig is
            sized for the checkout's hint. This needs the session's interop
            (powershell.exe), so run up from a shell opened in the distro on the Windows
            desktop, not over ssh; replacing a task a bootstrap script registered as an
            administrator takes one UAC prompt. The files are written first; then up reads
            what is in effect — systemd running, the VM's memory and processors — and when
            it falls short of what was written, stops naming the restart, which is yours,
            never dev's: `wsl --shutdown` from Windows, `Start-ScheduledTask -TaskName
            'Start-WSL-<distro>-Runner'`, then `dev runner up` again.

            A role declaring `confined: true` runs its work step as `#{RunnerRole::Confinement::USER}`, a separate
            non-admin identity, on a Mac or a Linux dev host. Up converges the same facts
            on both: the non-admin user in the
            data root's `#{DataRoot::GROUP}` group beside the runner user; the one-way sudoers
            edge from the runner user to it (NOPASSWD, SETENV — the operator on a Mac,
            `#{runner_user.name}` on Linux) and no edge back — the identity writes no brew prefix (pins
            are the dispatcher's, gems its own home), so a brew edge an earlier dev wrote
            is retired; the tap trusted as the identity. A Mac provisions the shared root
            (#{DataRoot::SHARED_ROOT}) and gives the identity its own colima when the checkout pins an
            image; a Linux host joins the identity to the root `dev up` made and has no
            engine for it. On a Linux host whose checkout pins an image the project's
            container is the identity: the only engine there is the runner user's docker,
            root-equivalent across the user line, so up converges no OS user and no
            sudoers edge for it — the runner user in the group and the root's shape alone.
            A Mac whose shared root is not what `dev runner status` inspects (group
            `#{DataRoot::GROUP}`, setgid, group-writable throughout) is re-granted, tree and
            all. What a slot needs beyond this — its `_work` tree, its service env naming
            the user (#{JobIdentity::AGENT_USER_ENV}) — is register's, per slot, after the ceremony;
            what the identity needs on the host beyond this (an agent CLI, say) is the
            declaring project's to converge.

            Up touches no slot: no service is bounced, and a job running on this host
            runs on. Nothing is recorded — every fact is re-derived from the host each
            time, and `dev runner status` reads the same facts back.

            Examples:
              dev runner up            # this host, as the checkout and its enrollments ask
          DESC
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        # Converge the host for the checkout at hand — or outside one, for
        # what the enrollments record.
        #
        # @raise [Dev::RunnerUser::GhLoginRequiredError] the runner user has no gh login and none could be asked for
        # @raise [Dev::HostReach::UnreachableError] the runner user cannot read the checkout's lock
        # @raise [Dev::WslRunnerHost::RestartRequiredError] a WSL change needs the distro restarted
        # @raise [Dev::JobIdentity::StepFailedError] an identity's admin step failed
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          project = context.project
          checkout = project && Dev::RunnerHost::Checkout.new(
            root: project.root,
            engine: project.engine,
            containerized: project.project_images.containerized?,
          )
          @runner_host_factory.call(context.ui).converge!(
            checkout: checkout,
            job_identities: project ? job_identities_at_hand(project) : [],
          )
        end

        private

        # The job identities the checkout's roles name: the confined identity
        # for a confined declaration, and for a reference as its declaring
        # repo declares it at the address the
        # reference aliases, at the series the lock pins that project at
        # (RoleAddressLoader) — what register converges for that role,
        # converged ahead of it.
        #
        # @param project [ProjectContext]
        # @return [Array<String>]
        # @raise [Dev::RunnerRole::Reference::PinNamesNoSeriesError] a referenced project the lock pins at a version of no series
        # @raise [RoleAddressLoader::NoSeriesError] a referenced project with no series tag to read at
        # @raise [RoleAddressLoader::QueryError] a referenced project whose dev.yml cannot be read
        # @raise [RoleAddressLoader::NotDeclaredError] a referenced project that does not declare the role
        sig { params(project: ProjectContext).returns(T::Array[String]) }
        def job_identities_at_hand(project)
          declared = Dev::RunnerHost.declared_identities(project.runner_roles)
          references = project.runner_roles.values.grep(Dev::RunnerRole::Reference)
          return declared if references.empty?

          pins = @pins_reader.call(project.root)
          referenced = references.filter_map { |reference| @role_address_loader.load(reference.address_for(pins)).as_referenced.confinement.user }
          (declared + referenced).uniq
        end
      end
    end
  end
end
