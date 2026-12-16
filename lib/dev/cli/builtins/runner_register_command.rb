# typed: strict
# frozen_string_literal: true

require "dev/cli/command"
require "dev/data_root"
require "dev/deps/lockfile"
require "dev/engine_provisioner"
require "dev/enrolled_runner"
require "dev/host_reach"
require "dev/job_identity"
require "dev/job_identity/darwin"
require "dev/job_identity/in_container"
require "dev/job_identity/linux"
require "dev/lifecycle/project_version"
require "dev/linux_data_root_provisioner"
require "dev/operator_access"
require "dev/cli/project_manifest"
require "dev/cli/role_resolver"
require "dev/runner_discovery"
require "dev/runner_slots"
require "dev/runner_group_contract"
require "dev/runner_groups"
require "dev/runner_registry"
require "dev/reach"
require "dev/job_gh_token"
require "dev/retired_job_hook"
require "dev/runner_role"
require "dev/runner_setup"
require "dev/runner_setup_config"
require "dev/slot_registration"
require "dev/runner_teardown"
require "dev/runner_user"
require "dev/wsl_conf"
require "dev/wsl_keepalive_task"
require "dev/version"
require "dev/wsl_runner_host"

module Dev
  module Cli
    module Builtins
      # `dev runner register`: converge the host, then enroll it as a
      # self-hosted runner. A registration declares the role its slots play
      # (RunnerRole); labels, group, scope, name and dir derive from it:
      #
      #   dev runner register                    # the repo's build host; label = the repo name
      #   dev runner register --labels ue-engine # a build host with custom capabilities
      #   dev runner register --role ue-farm     # a role dev.yml declares under runner_roles:
      #   dev runner register --org --role agent # a declared role with a group, at the org
      #   dev runner register --role agent       # a role dev.yml references (from: another project), this repo's lane
      #   dev runner register --org --role d3mlabs/ai-flow:agent   # a role by address, from any directory
      #
      # A role is what `--role` names (RoleResolver): an address,
      # `owner/repo:name[@ref]`, read from that project's dev.yml at its
      # series tag and bound as the project's own role; or a name in the
      # checkout's `runner_roles:` — its own declaration, or a `from:`
      # reference, an alias for the address. Scope is the checkout's: a
      # registration is the repo's unless `--org` puts it at the repo's
      # org, where a declared role with a group joins it — pinned to the
      # project's own workflows at its series. Outside a checkout, an
      # address's repo is the repo the registration is for. A referenced
      # role is always the repo's: the org pool it may name is its owner's
      # to register. A repo owned by a user account has no org
      # and `--org` is refused there. Any role at a public repo at repo scope is refused
      # (Reach::ExposedError). `--slots N` enrolls N runners with the same
      # labels; re-running keeps the count it finds, a smaller N retires the
      # surplus after asking. A family is `(scope, host, role)`, and
      # register sizes, amends and retires only the family it was asked for.
      #
      # The order of work: the operator's gh login is probed; the engine is
      # brought up when the checkout pins an image; on Linux the runner user
      # is converged (RunnerUser) and inside WSL2 the Windows side
      # (WslRunnerHost); the role's job identity, when it declares one, is
      # converged (JobIdentity); then the enrollment. An existing enrollment at the
      # scope has its labels amended in place on GitHub; only a scope
      # nothing serves gets the full enrollment (RunnerSetup).
      #
      # Two states stop register before it enrolls fresh, and ask (`--yes`
      # answers; "no" prints the by-hand `dev runner unregister` lines):
      # more than one local enrollment for the scope, or GitHub listing the
      # runner offline. A name at the scope held by a registration that is
      # not this family's own (same `.runner` id) is refused, never taken
      # over with `config.sh --replace`.
      #
      # Enrollment state is inspected, never recorded: the labels live on
      # GitHub, the scope and pool in the runner dir's own `.runner` record.
      # The run itself is (SlotRegistration): the flags, the checkout, the
      # role's address and the ref it was read at. The operator's view is
      # docs/runners.md.
      class RunnerRegisterCommand < BuiltinCommand
        extend T::Sig

        # The operator declined to unregister the superseded enrollments, so
        # register did not enroll: the message carries the by-hand remedy.
        # A RuntimeError so the CLI boundary prints it and exits 1.
        class SupersededEnrollmentsError < RuntimeError; end

        # The operator declined to unregister the slots past `--slots N`, so
        # register changed nothing: the message carries the by-hand remedy.
        class SurplusSlotsError < RuntimeError; end

        # A slot's name is registered at the scope by another family — not
        # this host's, this scope's and this group's own — so register did
        # not enroll rather than let `config.sh --replace` take it over
        # A RuntimeError so the CLI boundary prints it and exits 1.
        class RegistrationHeldError < RuntimeError; end

        ORG_FLAG = "--org"
        ROLE_FLAG = "--role"
        LABELS_FLAG = "--labels"
        SLOTS_FLAG = "--slots"
        GROUP_FLAG = "--group"

        # Where config.sh puts a registration naming no group: GitHub's own
        # default runner group, present in every org.
        DEFAULT_GROUP = RunnerRole::DEFAULT_POOL
        DIR_FLAG = "--dir"
        NAME_FLAG = "--name"
        REPO_FLAG = "--repo"
        AS_FLAG = "--as"
        YES_FLAG = "--yes"

        # The host's enrollments at a scope by slot: the dirs enrolled under
        # each slot's name (one is the steady state; more are `--replace`
        # leftovers).
        SlotMap = T.type_alias { T::Hash[Integer, T::Array[Dev::RunnerDiscovery::Enrollment]] }

        # Builds the RunnerSetup for the resolved config and flags, speaking
        # on the context's Ui; injected so tests can observe the wiring
        # without touching gh or the host.
        RunnerSetupFactory = T.type_alias do
          T.proc.params(
            config: RunnerSetupConfig,
            repo: T.nilable(String),
            org: T::Boolean,
            runner_user: T.nilable(Dev::RunnerUser),
            ui: Ui,
          ).returns(Dev::RunnerSetup)
        end

        # The host rule: the runner user for this host (nil off Linux), given
        # what `--as` named; injected for tests.
        RunnerUserFactory = T.type_alias { T.proc.params(name: T.nilable(String), ui: Ui).returns(T.nilable(Dev::RunnerUser)) }

        # The checkout's lock, as the reach check reads it; injected for tests.
        PinsReader = T.type_alias { T.proc.params(root: Pathname).returns(T::Array[Dev::Deps::Dependency]) }

        # The reach check for an identity; injected for tests.
        ReachFactory = T.type_alias { T.proc.params(identity: Dev::RunnerUser).returns(Dev::HostReach) }

        # Builds the job identity a role declares, for this host: the user
        # its jobs run as, spawned from the host rule's runner user (nil on
        # a Mac, where the operator is), speaking on the Ui, for a checkout
        # that pins an image or not (on Linux the latter picks the
        # in-container adapter); injected for tests.
        IdentityFactory = T.type_alias do
          T.proc.params(
            user: String,
            runner_user: T.nilable(String),
            ui: Ui,
            container: T::Boolean,
          ).returns(Dev::JobIdentity)
        end

        # Answers "owner/repo" for the enclosing checkout, or echoes the
        # `--repo` override; the gh boundary behind the derived label.
        RepoResolver = T.type_alias { T.proc.params(override: T.nilable(String)).returns(String) }

        # Builds the one-release migration that removes the job-started hook
        # dev 0.9.x left in a slot's dir (RetiredJobHook), writing as the
        # host rule's runner user (nil on a Mac, where the operator owns the
        # enrollments), speaking on the Ui; injected for tests.
        RetiredHookFactory = T.type_alias { T.proc.params(runner_user: T.nilable(Dev::RunnerUser), ui: Ui).returns(Dev::RetiredJobHook) }

        # Builds the jobs' gh credential for a host whose enrollments are
        # the operator's own (JobGhToken: `GH_TOKEN` in each slot's `.env`,
        # since the keychain login is unreadable from the service), asking
        # and speaking on the Ui; injected for tests.
        JobTokenFactory = T.type_alias { T.proc.params(ui: Ui).returns(Dev::JobGhToken) }

        # Builds the writer of the registration record each slot keeps
        # (SlotRegistration, dev#959), writing as the host rule's runner
        # user (nil on a Mac); injected for tests.
        RegistrationWriterFactory = T.type_alias { T.proc.params(runner_user: T.nilable(Dev::RunnerUser)).returns(Dev::SlotRegistration::Writer) }

        sig do
          params(
            runner_setup_factory: RunnerSetupFactory,
            identity_factory: IdentityFactory,
            repo_resolver: RepoResolver,
            discovery: Dev::RunnerDiscovery,
            registry: T.untyped,
            teardown: Dev::RunnerTeardown,
            engine_provisioner: Dev::EngineProvisioner,
            runner_user_factory: RunnerUserFactory,
            data_root_provisioner: T.nilable(Dev::LinuxDataRootProvisioner),
            wsl_runner_host: T.nilable(Dev::WslRunnerHost),
            pins_reader: PinsReader,
            reach_factory: ReachFactory,
            groups: T.nilable(Dev::RunnerGroups),
            refresher: Dev::OperatorAccess::Refresher,
            retired_hook_factory: RetiredHookFactory,
            job_token_factory: JobTokenFactory,
            role_resolver: RoleResolver,
            registration_writer_factory: RegistrationWriterFactory,
          ).void
        end
        def initialize(
          runner_setup_factory: ->(config, repo, org, runner_user, ui) {
            Dev::RunnerSetup.new(config:, repo:, org:, as_user: runner_user&.name, home: runner_user&.home, path: runner_user&.path, ui:)
          },
          identity_factory: ->(user, runner_user, ui, container) {
            Dev::JobIdentity.for_host(user: user, runner_user: runner_user, ui: ui, containerized: container)
          },
          repo_resolver: ->(override) { override || Dev::RunnerSetup.current_repo },
          discovery: Dev::RunnerDiscovery.new,
          # The GitHub boundary (#find/#amend!); T.untyped so tests fake it.
          registry: Dev::RunnerRegistry.new,
          # `dev runner unregister`'s implementation, for superseded enrollments.
          teardown: Dev::RunnerTeardown.new(discovery: discovery),
          # `dev up`'s engine step, run here for the checked-out repo's hint.
          engine_provisioner: Dev::EngineProvisioner.new,
          # The host rule (Linux: a runner user; elsewhere nil).
          runner_user_factory: ->(name, ui) { Dev::RunnerUser.for_host(name: name, ui: ui) },
          # The shared data root the runner user joins; nil off Linux.
          data_root_provisioner: Dev::LinuxDataRootProvisioner.for_host,
          # The Windows side a WSL runner needs; nil off WSL.
          wsl_runner_host: Dev::WslRunnerHost.for_host,
          pins_reader: ->(root) { Dev::Deps::LockfileStore.new(dir: root).read.pins },
          reach_factory: ->(identity) { Dev::HostReach.new(identity: identity) },
          # The org's runner groups, converged over the same registry.
          groups: nil,
          # How the operator's login is widened when the pre-flight offers it.
          refresher: Dev::OperatorAccess::DEFAULT_REFRESHER,
          retired_hook_factory: ->(runner_user, ui) { Dev::RetiredJobHook.new(as_user: runner_user&.name, ui: ui) },
          job_token_factory: ->(ui) { Dev::JobGhToken.new(ui: ui) },
          # What `--role` names: an address read at its series tag, or a
          # name the checkout declares or references (a reference at the
          # series the lock pins the declaring project at: the same lock
          # the reach check reads).
          role_resolver: RoleResolver.new(lock_reader: pins_reader),
          registration_writer_factory: ->(runner_user) { Dev::SlotRegistration::Writer.new(as_user: runner_user&.name) }
        )
          super()
          @groups = T.let(groups || Dev::RunnerGroups.new(registry: registry), Dev::RunnerGroups)
          # The operator's own preconditions, probed first.
          @operator_access = T.let(
            Dev::OperatorAccess.new(registry: registry, refresher: refresher),
            Dev::OperatorAccess,
          )
          @runner_setup_factory = runner_setup_factory
          @identity_factory = identity_factory
          @repo_resolver = repo_resolver
          @discovery = discovery
          @registry = registry
          @teardown = teardown
          @engine_provisioner = engine_provisioner
          @runner_user_factory = runner_user_factory
          @data_root_provisioner = data_root_provisioner
          @wsl_runner_host = wsl_runner_host
          @pins_reader = pins_reader
          @reach_factory = reach_factory
          @retired_hook_factory = retired_hook_factory
          @job_token_factory = job_token_factory
          @role_resolver = role_resolver
          @registration_writer_factory = registration_writer_factory
        end

        # The summary line, then what the operator needs at the prompt: who
        # does what in a registration, the Linux runner-user rule, the one
        # login command, the examples. The by-hand commands spell the
        # runner user as this host resolves it (RunnerUser.for_host: the
        # prefix's owner after a hand-over), so what `--help` prints on a
        # host registered `--as ci` is what to type there; off Linux the
        # rule's default stands in, since the text describes the Linux rule.
        # The user is named here, never converged: its Ui is spoken to by
        # nothing, and is the usage's own sink, stdout.
        sig { override.returns(String) }
        def desc
          usage_ui = NoUi.new(out: $stdout)
          runner_user = @runner_user_factory.call(nil, usage_ui) ||
            Dev::RunnerUser.new(name: Dev::RunnerUser::DEFAULT_NAME, ui: usage_ui)
          <<~DESC
            Enroll this host as a self-hosted runner in a role, converging its contracts

            Converges (engine, host rule, the role's job identity), then enrolls — or
            amends an existing enrollment's labels in place. Re-running is the
            idempotent no-op and the drift repair.

            A registration declares the ROLE its slots play; labels, group, scope, name
            and directory derive from it.

              build host    the default: bare register advertises the repo's own label,
                            --labels a custom set; no group, no job identity.
              <dev.yml>     a role this repo declares under runner_roles:, enrolled with
                            --role <name>. Its labels; optionally a runner `group:` pinned
                            to this project's own `workflows:` at the project's series
                            (v<major>, read from VERSION — never typed), and a
                            `job_identity:` — the OS user its jobs run as.
              <address>     any project's declared role, from any directory, enrolled
                            with --role owner/repo:<name> (d3mlabs/ai-flow:agent). The
                            declaration is read from that repo's dev.yml at its series
                            tag — v<major> of the VERSION on its default branch, the ref
                            the role's group pins its workflows at — so the slots are
                            held against the released contract; @<ref> on the address
                            reads an unreleased one (d3mlabs/ai-flow:agent@main). Outside
                            a checkout the address's repo is the repo this registration
                            is for; --repo names another.
              <reference>   a role this repo's runner_roles: references from another
                            project (`agent: { from: d3mlabs/ai-flow }`), enrolled with
                            --role <name> as this repo's own lane: an alias for the
                            address d3mlabs/ai-flow:agent, read at the series this
                            checkout's lock pins the project at (@v1 for a lock at 1.x —
                            the tag this repo's workflows call), at the project's own
                            series when the lock pins nothing from it. No group — a repo
                            has none, and the org pool the declaration may name is its
                            owner's: --org with a referenced role is refused. The slots
                            run this checkout, which installs the tool.

            Each slot's record (.dev-registration) keeps the role's address and the ref
            it was read at, beside the run as typed, so `dev runner status` holds the
            slot against the same declaration wherever it runs.

            A slot's jobs run the checkout they are given, whatever the role; a tool
            the checkout depends on (a `gh` pin in its dependencies.rb) is installed
            from its lock by the job's own `dev up`, which puts the tree's bin on the
            project PATH. Register records nothing about what a slot runs. A slot
            enrolled by dev 0.9.x carries a job-started hook in its runner dir
            (.env: #{Dev::RetiredJobHook::HOOK_ENV}, #{Dev::RetiredJobHook::STREAM_ENV}; #{Dev::RetiredJobHook::SCRIPT}) that installed a
            deployed head before each job: re-running register removes it and bounces
            the service once (this release's migration); `dev runner status` names a
            leftover as drift until then.

            Scope is the checkout's: without --org the slots are this repo's — its
            jobs through any of its workflows, no runner group — for every role, a
            grouped one included (its group is its org-scope reach; a repo has no
            runner groups). --repo a/b enrolls for that repo instead: a declared role
            keeps its own project's pins; the slots are a/b's. A repo's own lane in
            another project's role is that repo's to declare, as a reference in its
            dev.yml (`agent: { from: d3mlabs/ai-flow }`), and to register from its own
            checkout with --role; --repo is the fallback for a repo that declares
            nothing. --org
            puts them at the repo's org: a declared role with a group joins it (the group
            carries the workflow pin), --labels makes a custom set an org pool in a
            human's --group. A declared role without a group is always its repo's. A
            repo owned by a user account has no org, so --org is refused there. --role x
            with no declaration, or together with --labels, is refused; so is any role
            at repo scope for a PUBLIC repo, since any of its workflows — a fork PR's
            included — could then run on this host.

            Runner names are <hostname>-<role>[-n] (JPSFF-agent, JPSFF-agent-2, beside
            JPSFF-orchestrator…), the bare hostname for a build host; dirs are
            actions-runner-<role>[-n]. A family already enrolled keeps its names. Which
            role an enrollment plays is read from GitHub's labels, or for one GitHub
            has lost from the pool its .runner record names — never from its name or dir.

            Concurrency is the runner layer's: a self-hosted runner runs one job at a
            time, so a host that should run N jobs at once at a scope enrolls N slots
            (--slots N) — <name>, <name>-2 .. <name>-N, one dir and service each, the
            same labels on all. Re-running keeps the size it finds; a smaller --slots
            retires the surplus (asked first). Which repos may use an org host's slots is
            their runner group, and the repo this registration is for — the checkout's,
            or --repo's — is admitted to it. A declared role's group is dev's: created
            when missing, pinned to the project's workflows at its series, healed when
            the console drifted — nothing to remember; a selected group's selection is
            each repo's build concurrency on the host, so admission is deliberate, and
            a group declared `visibility: all` is open to every repo (nothing to gate;
            nothing admitted). --group names a human's group for other pools. A public
            repo may only use a pinned group; register refuses otherwise. A repo-scoped
            enrollment is that repo's alone (cellbound-3d's editor): its own label,
            which no org slot advertises, so its jobs never pool with the org's; its
            concurrency is its own --slots.

            Register never steals a registration. Runner names are unique per scope, and
            `config.sh --replace` would turn GitHub's refusal of a duplicate into a silent
            takeover of a runner that keeps running; so --replace is passed only for a name
            whose registration is this host's own — an enrollment of this family's (same
            scope, host and role) whose .runner id is the id GitHub holds — a name nothing
            holds enrolls without it, and any other collision refuses, naming the holder's
            labels and status: pass --name to enroll beside another family; unregister the
            stale dir when another host took this name after the registration was lost.

            A host may carry several families at different scopes (the box: its
            repo-scoped build runner, plus the org's slots of a declared role); each
            scope's enrollments are discovered and sized on their own. If a job sits at
            "Waiting for a runner" GitHub says no more than its requested labels: the
            org's Runners page must list an Idle runner carrying them in the role's group.

            Three identities meet in a registration:
              you (gh auth)         mints the registration token — repo admin, or admin:org with --org
              the runner user       owns the enrollment: the dir, config.sh's record, and the gh login
                                    every job on this host fetches private dependencies with
              root (sudo)           installs the service unit
            and a job writes to its own repo with its GITHUB_TOKEN, never with a host login.
            Your login is probed first — the call the registration will make (the org's
            runner groups with --org; the repo's runners otherwise) — before sudo or brew
            run: refused, register names what it needs that for and the classic-scope
            fix, offers `gh auth refresh -h github.com -s admin:org` (or -s repo) at a
            terminal, and stops otherwise.

            On Linux the runner user is `#{Dev::RunnerUser::DEFAULT_NAME}` by rule (--as renames it): created if absent, in
            docker and #{DataRoot::GROUP}, no password, no sudo; its commands and every job run on the
            host PATH (brew's bin and sbin, then the system's — nothing of yours), and
            Homebrew's shellenv lands in #{Dev::RunnerUser::PROFILE_D} so `sudo -iu` shells
            find gh. Jobs upgrade dev through brew, and brew is single-owner, so
            brew's prefix is the runner user's: register hands it over (one chown,
            announced) when someone else owns it; a package by hand on the host is then
            `sudo -iu #{runner_user.name} brew ...`. Nothing records the name: a host whose prefix
            belongs to a user other than you has that user as its runner user, and
            register, status and this text read it from the prefix (here: #{runner_user.name}).
            Your own `dev up` in a checkout there skips the host half (dev's self-update,
            the org Brewfile — the jobs converge it; by hand, `#{runner_user.host_up_command}`
            outside any checkout) and converges the checkout's pins through the runner
            user's brew, asking your password once (`sudo -u #{runner_user.name}`; no sudoers line is
            written for it).
            Brew loads nothing from a tap its user has not trusted, and trust is per
            user, so register also has the runner user trust the deployment's tap
            (`brew trust --tap <tap>`, as that user) — and you, as yourself, since your
            `dev up` reads the tap's formulae as you.
            Register needs the runner user logged in to gh — the machine user's token,
            #{Dev::RunnerUser.token_hint}
            (repo: the private fetches, under two owners; read:org: gh's own gate;
            read:packages: the same login pulls from ghcr) — and asks for it, input
            hidden, the first time; headless it prints the command instead and stops:
              #{runner_user.login_command}
            An enrollment running as anyone else is drift: register offers to retire it
            and enroll fresh as the runner user. On macOS the enrollment is yours (a
            per-user LaunchAgent); a job identity is the second identity there, and its
            own brew user — register has it trust the deployment's tap the same way.
            Your gh login lives in the keychain, which a job spawned by launchd cannot
            read, so on a Mac the jobs' credential is #{Dev::JobGhToken::KEY} in each slot's
            #{Dev::JobGhToken::ENV_FILE} (the runner exports it to every job): register asks for the
            same machine user's token the first time a slot lacks it, checks it through
            gh, writes it (owner-only) and bounces the service; `dev runner status`
            names a slot without it. Headless it prints the lines to add and stops.

            Inside a WSL2 distro, register also converges what a runner there needs to
            survive a reboot: WSL stops a distro ~20 s after its last client
            session ends, and the runner's systemd service is not a session, so a Task
            Scheduler task at log on (`Start-WSL-<distro>-Runner`) holds one open —
            `#{WslKeepaliveTask::EXECUTE} --headless wsl.exe -d <distro> -u root -- sleep infinity`, no time
            limit, one instance; systemd is enabled in #{WslConf::PATH}; and .wslconfig is
            sized for the checkout's hint (the `dev up` step, asserted here). This needs
            the session's interop (powershell.exe), so run register from a shell opened in
            the distro on the Windows desktop, not over ssh; replacing a task a bootstrap
            script registered as an administrator takes one UAC prompt. A restart dev asks
            for is yours (`wsl --shutdown`, then `Start-ScheduledTask` or a new logon).

            A role with a `job_identity:` runs its jobs as that OS user, on a Mac or a
            Linux dev host. Register converges the same facts on both: the non-admin
            user in the data root's `#{DataRoot::GROUP}` group beside the runner user; the one-way
            sudoers edge from the runner user to it (NOPASSWD, SETENV — the operator on a
            Mac, `#{runner_user.name}` on Linux) and no edge back — the identity writes no brew
            prefix (pins are the dispatcher's, gems its own home), so a brew edge an
            earlier register wrote is retired; the tap trusted as the identity; the
            `_work` tree group-writable; and the service env naming the user, the group
            and the slot (#{JobIdentity::AGENT_USER_ENV}, #{JobIdentity::AGENT_GROUP_ENV},
            #{JobIdentity::RUNNER_SLOT_ENV}) under a 002 umask — a LaunchAgent plist on a Mac, a systemd unit
            drop-in on Linux. A Mac provisions the shared root (#{DataRoot::SHARED_ROOT}) and
            gives the identity its own colima when the checkout pins an image; a Linux host
            joins the identity to the root `dev up` made and has no engine for it. On a
            Linux host whose checkout pins an image the project's container is the
            identity: the only engine there is the runner user's docker, root-equivalent
            across the user line, so register converges no OS user and no sudoers edge
            for such a slot — the runner user in the group and the root's shape alone —
            and its service env says #{JobIdentity::AGENT_SPAWN_ENV}=#{JobIdentity::CONTAINER_SPAWN} in place of the user: the
            dispatcher execs the agent into the checkout's persistent container, where the
            image's user carries the runner user's ids and sees no socket, no sudo and no
            home but the data root, the checkout and the Linuxbrew volume. `dev runner
            status` from that checkout prints the in-container fact on its engine line.
            A Mac whose shared root is not what `dev runner status` inspects (group
            `#{DataRoot::GROUP}`, setgid, group-writable throughout — a root from before the one group
            name, or re-grouped without setgid) is re-granted, tree and all, on its next
            register. What the identity needs on the host beyond this (an agent CLI,
            say) is the declaring project's to converge.

            Examples:
              dev runner register                      # this repo's build host: repo scope, label = the repo name, named <hostname>
              dev runner register --labels ue-engine   # a build host with custom capabilities
              dev runner register --role ue-farm       # a role this repo's dev.yml declares (runner_roles:)
              dev runner register --role agent         # a role this repo's dev.yml references (agent: { from: d3mlabs/ai-flow }): this repo's lane
              dev runner register --org --role agent   # a declared role with a group, at the org, named <hostname>-agent
              dev runner register --org --role agent --slots 3 # three jobs at once; this repo may use them
              dev runner register --org --role d3mlabs/ai-flow:agent --slots 3   # the same, from any directory, the role read at ai-flow's series tag
              dev runner register --role agent --slots 2       # this repo's own slots of the role, no group
              dev runner register --org --labels ue-engine --group ue-hosted   # a human's pool
          DESC
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(ORG_FLAG, desc: "enroll at the repo's org (needs admin:org): a declared role with a group joins it there; with --labels, an org pool instead of this repo's runner. Without it the slots are this repo's"),
            Cli::Flag.new(ROLE_FLAG, takes_value: true, desc: "what the slots are for: a role by address, owner/repo:<name>[@ref] (read from that project's dev.yml at its series tag), or a name this checkout's dev.yml declares or references (from: another project) under runner_roles: (named <host>-<role>); default: this repo's build host"),
            Cli::Flag.new(LABELS_FLAG, takes_value: true, desc: "comma-separated labels for a build host; default: the repo's name"),
            Cli::Flag.new(SLOTS_FLAG, takes_value: true, desc: "how many jobs this host runs at once at this scope: N runners, <name>, <name>-2 .. <name>-N; default: what is enrolled, else 1"),
            Cli::Flag.new(GROUP_FLAG, takes_value: true, desc: "--org: the runner group a build host's slots join (made once in the org's settings); a declared role's group is its own; default: #{DEFAULT_GROUP}"),
            Cli::Flag.new(DIR_FLAG, takes_value: true, desc: "the runner directory (one slot); default: actions-runner-<role> under the enrollment owner's home (a build host: -<first label>), -<n> per further slot"),
            Cli::Flag.new(NAME_FLAG, takes_value: true, desc: "the runner's name on GitHub (slot 1; further slots are <name>-<n>); default: <hostname>-<role>, the bare hostname for a build host. A name another family holds at the scope is refused, never replaced"),
            Cli::Flag.new(REPO_FLAG, takes_value: true, desc: "enroll for owner/repo instead of the enclosing checkout"),
            Cli::Flag.new(AS_FLAG, takes_value: true, desc: "Linux: the OS user the runner service runs as; default: the owner of brew's prefix once a register handed it over, #{Dev::RunnerUser::DEFAULT_NAME} before"),
            Cli::Flag.new(YES_FLAG, desc: "answer yes without asking: unregister superseded enrollments and surplus slots, leave the org's pool"),
          ]
        end

        # Converge, then enroll (or amend) every slot, then the steps the
        # enrollment enables.
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          # The one repo derivation (`--repo`, else the checkout's, else —
          # outside a checkout — the repo a `--role` address names): the
          # build host's label, the operator pre-flight, the reach and the
          # group's access all read it — after the usage checks, so a bare
          # --org is told what it is missing rather than what gh could not
          # resolve.
          address = role_address(args)
          resolve_repo = memoized { @repo_resolver.call(args.value(REPO_FLAG) || (context.project.nil? ? address&.repo : nil)) }
          # The declaring checkout's repo: the same answer without --repo,
          # the checkout's own under it.
          declaring_repo = args.value(REPO_FLAG) ? memoized { @repo_resolver.call(nil) } : resolve_repo
          selection = select_role(args, context, resolve_repo, declaring_repo)
          role = scoped(selection.role, args)
          repo = resolve_repo.call
          repository = @registry.repository(repo)
          org = resolve_org(args, repository)
          slots = resolve_slots(args)
          # The group is an org-side contract: a pinned role registered at
          # its repo joins none.
          contract = org ? role.group : nil
          config = RunnerSetupConfig.new(
            role: role,
            dir: args.value(DIR_FLAG),
            name: args.value(NAME_FLAG),
          )

          # The operator's login first, before sudo, brew or the engine: can
          # it do what this registration asks of it (mint tokens; at the org,
          # read and converge runner groups)? Refused, this is where it stops.
          @operator_access.check!(scope: org ? T.must(repo.split("/").first) : repo, org: org, ui: context.ui)

          # Who may land a job on these slots, as the role expects it
          # (Reach): computed here so a build host for a public repo is
          # refused before anything converges. The comparison against what
          # GitHub holds is `dev runner status`'s.
          role.expected_reach(Dev::Reach::Target.new(repo: repo, public: repository.public?, org_scoped: org))

          container = context.project&.project_images&.containerized? || false
          engine = context.project&.engine
          # The engine this host will build in, sized for this repo, before
          # the job identity (whose engine step assumes an engine exists).
          @engine_provisioner.provision!(resources: engine) if container

          # The host rule: who the enrollment belongs to. Its sudo work rides
          # the engine step's session; its gh login gates everything after;
          # and with a checkout, what that login can read of its lock is
          # checked now rather than discovered by a red run (HostReach).
          runner_user = @runner_user_factory.call(args.value(AS_FLAG), context.ui)
          if runner_user
            context.ui.frame("Host rule (#{runner_user.name})") do
              @data_root_provisioner&.provision!(ui: context.ui)
              runner_user.converge!
              runner_user.ensure_gh_authenticated!
              root = context.project&.root
              @reach_factory.call(runner_user).check!(@pins_reader.call(root)) if root
            end
          end

          # The WSL runner host: the logon keepalive, systemd and
          # `.wslconfig` a runner in a WSL2 distro needs to survive a reboot.
          # After the runner user (its wsl.conf write rides the same sudo
          # session), before any contract or enrollment: a host that goes
          # down at the next reboot is not one to enroll on.
          @wsl_runner_host&.converge!(resources: engine)

          # The role's job identity, spawned from the enrolling user's
          # service: the runner user on Linux, the operator on a Mac. Its
          # frame is named for the user, and opens only for a role that
          # declares one; its engine is converged only where the served
          # repo pins an image.
          identity = converge_identity(role, container: container, engine: engine, runner_user: runner_user, ui: context.ui)

          setup = @runner_setup_factory.call(config, args.value(REPO_FLAG), org, runner_user, context.ui)
          scope = setup.resolve_scope
          yes = args.flag?(YES_FLAG)
          # The org-side contract first: the group the slots will join must
          # exist, with its access, before config.sh names it.
          group = contract && @groups.converge!(contract, org: scope, ui: context.ui)
          # --dir is the operator picking the dir: no discovery, no detection.
          # The one enrollment that can be this host's own there is the
          # dir's own record (`own`, below) — a name GitHub holds under any
          # other registration is refused there like anywhere else. The
          # runner user's home is where the rule puts enrollments; the
          # operator's is where the ones from before it are.
          discovery = runner_user ? @discovery.also_under(runner_user.home) : @discovery
          at_scope = config.dir ? [] : discovery.enrollments_for(scope)
          picked = config.dir ? [discovery.at(setup.resolve_dir)].compact.select { |enrollment| enrollment.scope == scope } : []
          # GitHub's record of each, looked up once: what tells the families
          # apart below, and what the amend path reads.
          known = (at_scope + picked).to_h { |enrollment| [enrollment.name, @registry.find(scope: scope, name: enrollment.name)] }
          enrollments, _others = partition_family(at_scope, known, role)
          # Before anything is retired or enrolled: an enrollment of this
          # host's whose record GitHub holds under another registration id
          # is a look-alike, not this host's — refused here, with nothing
          # changed.
          refuse_look_alikes!(scope, config.dir ? picked : enrollments, known, ui: context.ui)
          # Named from the family's own enrollments — the `--dir`'s record
          # when the operator picked the dir — else from the role.
          naming = resolve_naming(config.dir ? picked : enrollments, config, setup)
          by_slot, runners = enrolled_slots(scope, enrollments, naming, config, known)

          if superseded?(enrollments, by_slot, runners, runner_user)
            retire!(scope, enrollments, by_slot, runners, runner_user, yes: yes, ui: context.ui)
            # Fresh from here: named and placed as a family with nothing
            # enrolled would be, not from what was just torn down.
            naming = resolve_naming([], config, setup)
            by_slot = {}
            runners = {}
          end

          # How many slots: what --slots says, else what is enrolled (the
          # highest slot — a gap is re-filled), else one.
          count = slots || by_slot.keys.max || 1
          # The slots that will enroll rather than amend, and for each
          # whether config.sh may --replace what GitHub holds under its name
          # — asked of every one before any enrolls or the surplus retires,
          # so a name another family holds stops register with nothing
          # changed.
          fresh = (1..count).reject do |slot|
            enrollment = by_slot[slot]&.first
            enrollment && runners.key?(enrollment.name)
          end
          own = config.dir ? picked : enrollments
          replacing = fresh.to_h { |slot| [slot, replace?(scope, fresh_slot_name(slot, naming), own, known, ui: context.ui)] }
          retire_surplus!(scope, by_slot.select { |slot, _dirs| slot > count }.values.flatten, yes: yes, ui: context.ui)

          retired_hook = @retired_hook_factory.call(runner_user, context.ui)
          # The jobs' credential where the operator owns the enrollments:
          # on the Linux rule the runner user's own login is it.
          job_token = runner_user ? nil : @job_token_factory.call(context.ui)
          # What this run is, for every slot it touches: the remedy `dev
          # runner status` names when one drifts, and the declaration the
          # slot was enrolled against (SlotRegistration).
          registration = Dev::SlotRegistration.new(
            checkout: context.project&.root&.to_s, repo: repo, org: org, role: args.value(ROLE_FLAG),
            repo_given: !args.value(REPO_FLAG).nil?, job_identity: role.job_identity, dev_version: Dev::Version.current,
            role_address: selection.address&.without_ref, role_ref: selection.ref,
          )
          registration_writer = @registration_writer_factory.call(runner_user)
          (1..count).each do |slot|
            enrollment = by_slot[slot]&.first
            runner = enrollment && runners[enrollment.name]
            if enrollment && runner
              amend_enrollment(scope, enrollment, runner, config, ui: context.ui)
              @groups.place!(group, runner, org: scope, ui: context.ui) if group
              identity&.after_enroll!(runner_dir: enrollment.dir, slot: slot)
              retired_hook.remove!(runner_dir: enrollment.dir)
              job_token&.ensure!(runner_dir: enrollment.dir)
              registration_writer.write!(registration, runner_dir: enrollment.dir)
              next
            end

            replace = replacing.fetch(slot)
            slot_setup = setup
            if enrollment || slot > 1 || named_apart?(naming, config, setup) || replace
              # GitHub has lost this enrollment (or --name renames it): the
              # re-enrollment reuses the discovered dir, never a second one.
              # A slot beyond the first is named and placed from slot 1. A
              # family named apart from the hostname names slot 1 too — the
              # hostname is the other family's. And a slot taking its own
              # held name over is told it may.
              slot_config = RunnerSetupConfig.new(
                role: role,
                dir: enrollment&.dir || naming.slot_dir(slot),
                name: fresh_slot_name(slot, naming),
                replace: replace,
              )
              slot_setup = @runner_setup_factory.call(slot_config, args.value(REPO_FLAG), org, runner_user, context.ui)
            end
            slot_setup.run
            identity&.after_enroll!(runner_dir: slot_setup.resolve_dir, slot: slot)
            retired_hook.remove!(runner_dir: slot_setup.resolve_dir)
            job_token&.ensure!(runner_dir: slot_setup.resolve_dir)
            registration_writer.write!(registration, runner_dir: slot_setup.resolve_dir)
          end

          converge_access!(scope, group, repo, ui: context.ui) if org
        end

        private

        # The role's job identity, converged: the user, the group, the
        # sudoers edge, the data root, brew's locks, the tap — and its own
        # engine when the served repo pins an image, sized from the repo's
        # hint. Which adapter that is depends on the container fact too:
        # on Linux an image-built repo's identity is the project's
        # container, with no user and no edge to converge (JobIdentity
        # .for_host). nil for a role whose jobs run as the runner user.
        #
        # @param role [Dev::RunnerRole]
        # @param container [Boolean] whether the served repo's lock pins an image
        # @param engine [Dev::EngineResources::Hint, nil] the repo's engine hint
        # @param runner_user [Dev::RunnerUser, nil] the host rule's user; nil on a Mac
        # @param ui [Ui]
        # @return [Dev::JobIdentity, nil]
        sig do
          params(
            role: RunnerRole,
            container: T::Boolean,
            engine: T.nilable(Dev::EngineResources::Hint),
            runner_user: T.nilable(Dev::RunnerUser),
            ui: Ui,
          ).returns(T.nilable(Dev::JobIdentity))
        end
        def converge_identity(role, container:, engine:, runner_user:, ui:)
          user = role.job_identity
          return nil unless user

          identity = @identity_factory.call(user, runner_user&.name, ui, container)
          ui.frame("Job identity (#{user})") do
            identity.converge!
            identity.ensure_engine!(cpus: engine&.cpus, memory_gib: engine&.memory_gib, disk_gib: engine&.disk_gib) if container
          end
          identity
        end

        # Who may use the slots: the repo this registration is for — the
        # checkout's, or `--repo`'s, the same derivation as the org and the
        # label — is admitted to their group. Slots naming no group
        # sit in GitHub's Default, so that is the group converged for them.
        #
        # @param scope [String] the org
        # @param group [Dev::RunnerRegistry::Group, nil] the contract's group, when one was obliged
        # @param repo [String] the repo this registration is for
        # @param ui [Ui]
        sig { params(scope: String, group: T.nilable(Dev::RunnerRegistry::Group), repo: String, ui: Ui).void }
        def converge_access!(scope, group, repo, ui:)
          access = group || @registry.group(org: scope, name: DEFAULT_GROUP)
          return if access.nil?

          @groups.admit!(access, repo, org: scope, ui: ui)
        end

        # `--slots N`: how many slots, a positive integer; nil leaves it
        # to what is enrolled. More than one slot in one `--dir` is a
        # contradiction — every slot is its own dir.
        #
        # @param args [Cli::ParsedArgs]
        # @return [Integer, nil]
        # @raise [ArgumentError]
        sig { params(args: Cli::ParsedArgs).returns(T.nilable(Integer)) }
        def resolve_slots(args)
          raw = args.value(SLOTS_FLAG)
          return nil if raw.nil?

          slots = begin
            Integer(raw)
          rescue ArgumentError
            raise ArgumentError, "--slots takes a positive integer, not #{raw.inspect}"
          end
          raise ArgumentError, "--slots takes a positive integer, not #{raw.inspect}" if slots < 1
          raise ArgumentError, "--dir names one slot's dir — drop it to enroll #{slots} slots (each gets its own)" if slots > 1 && args.value(DIR_FLAG)

          slots
        end

        # The scope's enrollments split into this family's and the other
        # families'. A family is `(scope, host, role)`: the slots one
        # `register` enrolls. An enrollment GitHub still lists is this
        # role's when the role claims its labels (RunnerRole#claims?): they
        # share a label with the role's — drift within the family is
        # amended in place; a set with nothing in common is another role's
        # family. One GitHub has lost is told by the pool its own `.runner`
        # record names: this role's pool is this family's; Default (a
        # registration placed in no group) is any role's to take over;
        # another role's pool is another family's.
        # Neither the dir's name nor the runner's is parsed for this. An
        # enrollment of another role is never sized, amended or retired
        # here.
        #
        # @param enrollments [Array<Dev::RunnerDiscovery::Enrollment>] every enrollment at the scope
        # @param known [Hash{String => Runner, nil}] GitHub's record by name; nil where lost
        # @param role [Dev::RunnerRole] this family's role
        # @return [[Array<Enrollment>, Array<Enrollment>]] this family's, the others'
        sig do
          params(
            enrollments: T::Array[Dev::RunnerDiscovery::Enrollment],
            known: T::Hash[String, T.nilable(Dev::RunnerRegistry::Runner)],
            role: RunnerRole,
          ).returns([T::Array[Dev::RunnerDiscovery::Enrollment], T::Array[Dev::RunnerDiscovery::Enrollment]])
        end
        def partition_family(enrollments, known, role)
          enrollments.partition do |enrollment|
            runner = known[enrollment.name]
            if runner
              role.claims?(runner.custom_labels)
            else
              enrollment.pool == RunnerRole::DEFAULT_POOL || enrollment.pool == role.pool_name
            end
          end
        end

        # How this host's slots at the scope are named: slot 1 by `--name`,
        # else by the one base the family's enrollments share (an enrolled
        # family keeps its names), else by the role (RunnerRole#slot_base):
        # `<hostname>-<role>` for a grouped or user role, the bare hostname
        # for a build host. Several roles share a host at one org scope and
        # runner names are unique there, so the role is in the name. A
        # collision this naming does not avoid is `replace?`'s refusal,
        # never a rename. Slot 1's dir is its enrollment's when one exists,
        # else the setup's default (`--dir` included).
        #
        # @param enrollments [Array<Dev::RunnerDiscovery::Enrollment>] this family's
        # @param config [Dev::RunnerSetupConfig]
        # @param setup [Dev::RunnerSetup]
        # @return [Dev::RunnerSlots]
        sig do
          params(
            enrollments: T::Array[Dev::RunnerDiscovery::Enrollment],
            config: RunnerSetupConfig,
            setup: Dev::RunnerSetup,
          ).returns(Dev::RunnerSlots)
        end
        def resolve_naming(enrollments, config, setup)
          bases = enrollments.map { |enrollment| Dev::RunnerSlots.base_of(enrollment.name) }.uniq
          base = config.name || (bases.length == 1 ? T.must(bases.first) : nil) || config.role.slot_base(setup.resolve_name)
          provisional = Dev::RunnerSlots.new(base: base, dir: setup.resolve_dir)
          first = enrollments.find { |enrollment| provisional.slot_of(enrollment.name) == 1 }
          first ||= enrollments.first if config.name && enrollments.length == 1
          Dev::RunnerSlots.new(base: base, dir: first ? first.dir : setup.resolve_dir)
        end

        # Whether the family's base is one the setup would not derive on its
        # own — a role's `<hostname>-<role>`, or `--name` — so slot 1 must be
        # told its name.
        #
        # @param naming [Dev::RunnerSlots]
        # @param config [Dev::RunnerSetupConfig]
        # @param setup [Dev::RunnerSetup]
        # @return [Boolean]
        sig { params(naming: Dev::RunnerSlots, config: RunnerSetupConfig, setup: Dev::RunnerSetup).returns(T::Boolean) }
        def named_apart?(naming, config, setup)
          naming.base != (config.name || setup.resolve_name)
        end

        # The name a fresh slot enrolls under: the family's naming — slot 1
        # as `<base>`, slot n as `<base>-<n>`, never two slots under one
        # name.
        #
        # @param slot [Integer] 1-based
        # @param naming [Dev::RunnerSlots]
        # @return [String]
        sig { params(slot: Integer, naming: Dev::RunnerSlots).returns(String) }
        def fresh_slot_name(slot, naming)
          naming.slot_name(slot)
        end

        # Refuse when a local enrollment's name is held on GitHub by a
        # registration that is not the one the enrollment records
        # Own is the registration, not the name: names are
        # reused (another machine with this hostname, enrolled after this
        # registration was lost), ids are not, so a `.runner` under the
        # name with another id is a look-alike — and `--replace`, or the
        # retire-and-enroll-fresh path, would take the other machine's
        # runner over. Said before anything is torn down or enrolled.
        #
        # @param scope [String]
        # @param enrollments [Array<Dev::RunnerDiscovery::Enrollment>] this host's candidates: the family's, or the `--dir`'s
        # @param known [Hash{String => Runner, nil}] GitHub's record by discovered name; nil where lost
        # @param ui [Ui] the refusal is said here before it is raised
        # @raise [RegistrationHeldError] when a name is held by another registration
        sig do
          params(
            scope: String,
            enrollments: T::Array[Dev::RunnerDiscovery::Enrollment],
            known: T::Hash[String, T.nilable(Dev::RunnerRegistry::Runner)],
            ui: Ui,
          ).void
        end
        def refuse_look_alikes!(scope, enrollments, known, ui:)
          enrollments.each do |enrollment|
            holder = known.fetch(enrollment.name) { @registry.find(scope: scope, name: enrollment.name) }
            next if holder.nil? || holder.id == enrollment.agent_id

            ui.note("{{x}} '#{enrollment.name}' at #{scope} is registered by another host under this family's name " \
              "(labels: #{holder.custom_labels.join(",")}, #{holder.status}); this host's #{enrollment.display_dir} records a registration " \
              "GitHub no longer holds — dev runner unregister it, then re-run")
            raise RegistrationHeldError, "nothing changed: '#{enrollment.name}' at #{scope} is not this host's registration to replace"
          end
        end

        # Whether config.sh may `--replace` the registration held under
        # `name` at the scope: no when nothing holds it (nothing
        # to replace); yes only when the holder is this host's own
        # registration — an enrollment of this family's (same scope, host
        # and group by partition_family's construction; the `--dir`'s own
        # record when the operator picked the dir) whose `.runner` id *is*
        # the id GitHub holds under the name. Own is the registration, not
        # the name (refuse_look_alikes! has already said so of any local
        # record under the name with another id). Any other holder is a refusal
        # naming it, since GitHub would refuse the duplicate and `--replace`
        # would turn that into a silent takeover of a runner that keeps
        # running. GitHub's record is read once per name: the discovered
        # names' from the partition's lookup, a fresh slot's here.
        #
        # @param scope [String]
        # @param name [String] the name the slot would enroll under
        # @param own [Array<Dev::RunnerDiscovery::Enrollment>] the enrollments that may be this host's own: the family's, or the `--dir`'s
        # @param known [Hash{String => Runner, nil}] GitHub's record by discovered name; nil where lost
        # @param ui [Ui] the refusal is said here before it is raised
        # @return [Boolean]
        # @raise [RegistrationHeldError] when a registration not this host's holds the name
        sig do
          params(
            scope: String,
            name: String,
            own: T::Array[Dev::RunnerDiscovery::Enrollment],
            known: T::Hash[String, T.nilable(Dev::RunnerRegistry::Runner)],
            ui: Ui,
          ).returns(T::Boolean)
        end
        def replace?(scope, name, own, known, ui:)
          holder = known.fetch(name) { @registry.find(scope: scope, name: name) }
          return false if holder.nil?

          return true if own.any? { |enrollment| enrollment.name == name && enrollment.agent_id == holder.id }

          ui.note("{{x}} '#{name}' at #{scope} is registered by another family " \
            "(labels: #{holder.custom_labels.join(",")}, #{holder.status}) — pass #{NAME_FLAG} to enroll beside it")
          raise RegistrationHeldError, "nothing changed: '#{name}' at #{scope} is another family's registration, not this one's to replace"
        end

        # The enrolled slots: by slot, the dirs enrolled under its name (one
        # is the steady state), and GitHub's record of each by name (absent
        # when GitHub has lost it). One enrollment under another name with
        # `--name` is a rename: it is slot 1, looked up under its new name —
        # the registry's answer says whether GitHub already knows the new
        # name (amend) or the re-enrollment renames.
        #
        # @param scope [String]
        # @param enrollments [Array<Dev::RunnerDiscovery::Enrollment>] this family's
        # @param naming [Dev::RunnerSlots]
        # @param config [Dev::RunnerSetupConfig]
        # @param known [Hash{String => Runner, nil}] GitHub's record by enrollment name; nil where lost
        # @return [[Hash{Integer => Array<Enrollment>}, Hash{String => Runner}]]
        sig do
          params(
            scope: String,
            enrollments: T::Array[Dev::RunnerDiscovery::Enrollment],
            naming: Dev::RunnerSlots,
            config: RunnerSetupConfig,
            known: T::Hash[String, T.nilable(Dev::RunnerRegistry::Runner)],
          ).returns([SlotMap, T::Hash[String, Dev::RunnerRegistry::Runner]])
        end
        def enrolled_slots(scope, enrollments, naming, config, known)
          by_slot = T.let({}, SlotMap)
          enrollments.each do |enrollment|
            slot = naming.slot_of(enrollment.name)
            (by_slot[slot] ||= []) << enrollment if slot
          end
          renamed = config.name && by_slot.empty? && enrollments.length == 1
          by_slot = { 1 => enrollments } if renamed

          runners = {}
          by_slot.values.flatten.each do |member|
            runner = renamed ? @registry.find(scope: scope, name: T.must(config.name)) : known[member.name]
            runners[member.name] = runner if runner
          end
          [by_slot, runners]
        end

        # Whether what is on disk is not what is serving GitHub: two dirs
        # enrolled under one slot's name (one name, one registration — the
        # rest are `--replace` leftovers), an enrollment at the scope
        # outside this host's slots (another host's name, or this one's before a
        # rename nobody asked for), a slot GitHub lists offline (nothing
        # runs it), or — under the host rule — an enrollment running as
        # someone other than the runner user. A slot GitHub has lost is not
        # this case: the re-enrollment path reuses its dir.
        #
        # @param enrollments [Array<Dev::RunnerDiscovery::Enrollment>] every one at the scope
        # @param by_slot [Hash{Integer => Array<Enrollment>}] this host's slots
        # @param runners [Hash{String => Dev::RunnerRegistry::Runner}] GitHub's record per member
        # @param runner_user [Dev::RunnerUser, nil] the host rule's user
        # @return [Boolean]
        sig do
          params(
            enrollments: T::Array[Dev::RunnerDiscovery::Enrollment],
            by_slot: SlotMap,
            runners: T::Hash[String, Dev::RunnerRegistry::Runner],
            runner_user: T.nilable(Dev::RunnerUser),
          ).returns(T::Boolean)
        end
        def superseded?(enrollments, by_slot, runners, runner_user)
          !duplicated(by_slot).empty? || !strangers(enrollments, by_slot).empty? ||
            runners.values.any? { |runner| !runner.online? } || !drifted(enrollments, runner_user).empty?
        end

        # The slots more than one dir is enrolled under.
        #
        # @param by_slot [Hash{Integer => Array<Enrollment>}]
        # @return [Array<Array<Enrollment>>]
        sig { params(by_slot: SlotMap).returns(T::Array[T::Array[Dev::RunnerDiscovery::Enrollment]]) }
        def duplicated(by_slot)
          by_slot.values.select { |dirs| dirs.length > 1 }
        end

        # The enrollments at the scope that are none of this host's slots.
        #
        # @param enrollments [Array<Enrollment>]
        # @param by_slot [Hash{Integer => Array<Enrollment>}]
        # @return [Array<Enrollment>]
        sig { params(enrollments: T::Array[Dev::RunnerDiscovery::Enrollment], by_slot: SlotMap).returns(T::Array[Dev::RunnerDiscovery::Enrollment]) }
        def strangers(enrollments, by_slot)
          enrollments - by_slot.values.flatten
        end

        # The enrollments owned by someone other than the runner user; none
        # without a runner user.
        #
        # @param enrollments [Array<Dev::RunnerDiscovery::Enrollment>]
        # @param runner_user [Dev::RunnerUser, nil]
        # @return [Array<Dev::RunnerDiscovery::Enrollment>]
        sig do
          params(enrollments: T::Array[Dev::RunnerDiscovery::Enrollment], runner_user: T.nilable(Dev::RunnerUser))
            .returns(T::Array[Dev::RunnerDiscovery::Enrollment])
        end
        def drifted(enrollments, runner_user)
          return [] unless runner_user

          enrollments.reject { |enrollment| enrollment.owner == runner_user.name }
        end

        # List the superseded enrollments, ask, and unregister them all —
        # or, declined, raise with the by-hand remedy having changed nothing.
        #
        # @param scope [String]
        # @param enrollments [Array<Dev::RunnerDiscovery::Enrollment>] every one at the scope
        # @param by_slot [Hash{Integer => Array<Enrollment>}] this host's slots
        # @param runners [Hash{String => Dev::RunnerRegistry::Runner}]
        # @param runner_user [Dev::RunnerUser, nil] the host rule's user
        # @param yes [Boolean] `--yes`: answer the question without asking
        # @param ui [Ui] asks; no terminal is a no
        # @raise [SupersededEnrollmentsError] when the operator declines
        sig do
          params(
            scope: String,
            enrollments: T::Array[Dev::RunnerDiscovery::Enrollment],
            by_slot: SlotMap,
            runners: T::Hash[String, Dev::RunnerRegistry::Runner],
            runner_user: T.nilable(Dev::RunnerUser),
            yes: T::Boolean,
            ui: Ui,
          ).void
        end
        def retire!(scope, enrollments, by_slot, runners, runner_user, yes:, ui:)
          signs = []
          duplicated(by_slot).each do |dirs|
            signs << "#{dirs.length} local enrollments named '#{T.must(dirs.first).name}'"
          end
          strangers(enrollments, by_slot).each do |enrollment|
            signs << "an enrollment named '#{enrollment.name}' that is none of this host's slots"
          end
          runners.each do |name, runner|
            signs << "GitHub lists '#{name}' offline" unless runner.online?
          end
          drifted(enrollments, runner_user).each do |enrollment|
            signs << "an enrollment that runs as #{enrollment.owner}, not #{T.must(runner_user).name}"
          end
          ui.note("{{x}} #{scope} has #{signs.join(" and ")} — the enrollment on disk is not what should be serving GitHub:")
          enrollments.each do |enrollment|
            ui.note("    #{enrollment.display_dir} (#{enrollment.service_installed ? "service installed" : "no service"})")
          end

          unless yes || ui.confirm("Unregister these and enroll fresh?")
            remedy = enrollments.map { |enrollment| "  dev runner unregister #{enrollment.display_dir}" }.join("\n")
            raise SupersededEnrollmentsError,
              "nothing changed. Unregister them yourself, then re-run register:\n#{remedy}"
          end

          enrollments.each { |enrollment| @teardown.teardown!(enrollment, ui: ui) }
        end

        # `--slots N` under what is enrolled: list the slots past N, ask, and
        # unregister them — or, declined, raise having changed nothing.
        #
        # @param scope [String]
        # @param surplus [Array<Dev::RunnerDiscovery::Enrollment>] the slots past the asked count
        # @param yes [Boolean]
        # @param ui [Ui] asks; no terminal is a no
        # @raise [SurplusSlotsError] when the operator declines
        sig { params(scope: String, surplus: T::Array[Dev::RunnerDiscovery::Enrollment], yes: T::Boolean, ui: Ui).void }
        def retire_surplus!(scope, surplus, yes:, ui:)
          return if surplus.empty?

          ui.note("#{scope} has #{surplus.length} more slot#{"s" if surplus.length > 1} than asked for:")
          surplus.each { |enrollment| ui.note("    #{enrollment.name} (#{enrollment.display_dir})") }
          unless yes || ui.confirm("Unregister #{surplus.length == 1 ? "it" : "them"}?")
            remedy = surplus.map { |enrollment| "  dev runner unregister #{enrollment.display_dir}" }.join("\n")
            raise SurplusSlotsError, "nothing changed. Unregister them yourself, or re-run with the slots you have:\n#{remedy}"
          end

          surplus.each { |enrollment| @teardown.teardown!(enrollment, ui: ui) }
        end

        # The amend path: the discovered enrollment still exists on GitHub
        # and is online, so converge its custom labels in place — the
        # service, name, and dir all stay put.
        #
        # @param scope [String]
        # @param enrollment [Dev::RunnerDiscovery::Enrollment]
        # @param runner [Dev::RunnerRegistry::Runner] GitHub's record of it
        # @param config [Dev::RunnerSetupConfig]
        # @param ui [Ui] the amend is a spin (captured gh); nothing to do, a note
        sig do
          params(
            scope: String,
            enrollment: Dev::RunnerDiscovery::Enrollment,
            runner: Dev::RunnerRegistry::Runner,
            config: RunnerSetupConfig,
            ui: Ui,
          ).void
        end
        def amend_enrollment(scope, enrollment, runner, config, ui:)
          name = config.name || enrollment.name
          desired = config.labels.split(",")
          if runner.custom_labels.sort == desired.sort
            ui.note("{{v}} Runner '#{name}' already serves #{scope} with labels #{config.labels} — nothing to amend")
          else
            ui.spin("Amending labels of '#{name}' at #{scope}: #{runner.custom_labels.join(",")} → #{config.labels}") do
              @registry.amend!(scope: scope, runner_id: runner.id, labels: desired)
            end
          end
        end

        # Whether the registration is made at the org: `--org` says so, for
        # any role. A repo owned by a user account has no org — a user
        # account has no runner groups, so there is nothing to register at
        # — and `--org` is refused there.
        #
        # @param args [Cli::ParsedArgs]
        # @param repository [Dev::RunnerRegistry::Repository] the repo this registration is for
        # @return [Boolean]
        # @raise [ArgumentError] when `--org` names a user account's repo
        sig { params(args: Cli::ParsedArgs, repository: RunnerRegistry::Repository).returns(T::Boolean) }
        def resolve_org(args, repository)
          org = args.flag?(ORG_FLAG)
          return org unless org && repository.user_owned?

          owner = T.must(repository.full_name.split("/").first)
          raise ArgumentError,
            "#{owner} is a user account: it has no runner groups, so the registration is #{repository.full_name}'s — drop #{ORG_FLAG}"
        end

        # The address `--role` spells, when it spells one rather than a
        # name — parsed first, since outside a checkout its repo is the
        # repo the registration is for.
        #
        # @param args [Cli::ParsedArgs]
        # @return [Dev::RunnerRole::Address, nil] nil without `--role`, or with a bare name
        # @raise [Dev::RunnerRole::Address::MalformedAddressError] a spelling that names a repo but is not an address
        sig { params(args: Cli::ParsedArgs).returns(T.nilable(RunnerRole::Address)) }
        def role_address(args)
          text = args.value(ROLE_FLAG)
          return nil unless text && RunnerRole::Address.spelled?(text)

          RunnerRole::Address.parse(text)
        end

        # The role this registration declares, by precedence: `--role` (an
        # address, or a name the checkout's dev.yml declares or references
        # under `runner_roles:` — RoleResolver; anything else is refused
        # naming the three spellings), `--labels` (a build host with those
        # capabilities, in a human's `--group` at the org), else the repo's
        # build host with the repo's GitHub name, lowercased, as label
        # (Dev::EnrolledRunner). Bare --org is a usage error: org scope has
        # nothing to derive a role from. So is bare register outside a
        # project. `--role x --labels y` and `--org` with a role that has no
        # group of its own at the org are refused.
        #
        # @param args [Cli::ParsedArgs]
        # @param context [Dev::Cli::ExecutionContext]
        # @param resolve_repo [Proc] derives the repo this registration is for, asked only when the role derives from it
        # @param declaring_repo [Proc] derives the enclosing checkout's repo — the one a declared role binds to
        # @return [RoleResolver::Resolution] the role as declared, with its address and the ref read; a build host with neither
        # @raise [ArgumentError] on an underivable or contradictory request
        # @raise [Dev::EnrolledRunner::MalformedRepoError] when the repo (`--repo`) is not an owner/repo
        # @raise [Dev::RunnerSetup::Error] when gh cannot resolve the checkout
        # @raise [Dev::RunnerRole::DeclarationError] when a declared role pins workflows and its project keeps no semver VERSION
        # @raise [Dev::RunnerRole::Reference::PinNamesNoSeriesError] a reference whose project the lock pins at a version of no series
        # @raise [RoleAddressLoader::NoSeriesError] an address of a project with no series tag to read at
        # @raise [RoleAddressLoader::QueryError] an address or reference whose declaration cannot be read
        # @raise [RoleAddressLoader::NotDeclaredError] an address or reference the declaring project does not declare
        sig do
          params(
            args: Cli::ParsedArgs, context: ExecutionContext, resolve_repo: T.proc.returns(String), declaring_repo: T.proc.returns(String),
          ).returns(RoleResolver::Resolution)
        end
        def select_role(args, context, resolve_repo, declaring_repo)
          org = args.flag?(ORG_FLAG)
          named_role = args.value(ROLE_FLAG)
          explicit = args.value(LABELS_FLAG)
          group = args.value(GROUP_FLAG)
          raise ArgumentError, "runner groups partition an org's runners — #{GROUP_FLAG} goes with #{ORG_FLAG}" if group && !org

          if named_role
            raise ArgumentError, "#{ROLE_FLAG} #{named_role} declares the labels — drop #{LABELS_FLAG}" if explicit

            return named_role_selection(named_role, context, org, declaring_repo)
          end

          role = if explicit
            labels = explicit.split(",").map(&:strip)
            RunnerRole.build_host(labels: labels, group: group && RunnerGroupContract.new(name: group))
          else
            if org
              raise ArgumentError,
                "an org runner's role is not derivable — pass #{ROLE_FLAG} <name> (a role this checkout's dev.yml declares), " \
                  "#{ROLE_FLAG} owner/repo:<name> (a role by address) or --labels"
            end
            if context.project.nil?
              raise ArgumentError,
                "the repo label derives from the enclosing checkout (which also sizes the engine) — " \
                  "run inside one or pass --labels"
            end
            RunnerRole.build_host(labels: [Dev::EnrolledRunner.for(resolve_repo.call).label])
          end
          RoleResolver::Resolution.new(role: role, address: nil, ref: nil)
        end

        # The role as it registers: `--group` must be the role's own when
        # the role has one, and without --org the slots are this repo's,
        # for every role — a declared role's group is its org-scope reach,
        # and a repo has no runner groups for config.sh to name
        # (RunnerRole#at_repo_scope).
        #
        # @param role [Dev::RunnerRole] the role as declared
        # @param args [Cli::ParsedArgs]
        # @return [Dev::RunnerRole]
        # @raise [ArgumentError] `--group` naming another group than the role's own
        sig { params(role: RunnerRole, args: Cli::ParsedArgs).returns(RunnerRole) }
        def scoped(role, args)
          group = args.value(GROUP_FLAG)
          if group && role.org_scoped? && group != T.must(role.group).name
            raise ArgumentError,
              "the #{role.name} role sits in the '#{T.must(role.group).name}' runner group (pinned to its project's workflows) — drop #{GROUP_FLAG} #{group}"
          end

          args.flag?(ORG_FLAG) ? role : role.at_repo_scope
        end

        # The role `--role` names (RoleResolver), under register's scope
        # rules. A declaration — the checkout's, or the one at an address —
        # is bound to its own project's repo and series: its workflow pins
        # are the project's, whichever repo the registration serves
        # (`--repo` enrolls this project's role for another repo's lane). A
        # declared role without a group is its repo's — org scope needs a
        # group to fix the slots' reach — and `--org` is refused for it.
        #
        # A reference is this repo's own lane, read at the address it
        # aliases at the series the checkout's lock pins the project at:
        # `--org` is refused before anything is read, since the org pool
        # the declaration may name is its owner's to register — by
        # address, from anywhere.
        #
        # @param text [String] the `--role` value
        # @param context [Dev::Cli::ExecutionContext]
        # @param org [Boolean] `--org`
        # @param declaring_repo [Proc] the enclosing checkout's repo
        # @return [RoleResolver::Resolution]
        # @raise [ArgumentError]
        # @raise [Dev::RunnerRole::DeclarationError]
        # @raise [Dev::RunnerRole::Reference::PinNamesNoSeriesError]
        # @raise [RoleAddressLoader::NoSeriesError]
        # @raise [RoleAddressLoader::QueryError]
        # @raise [RoleAddressLoader::NotDeclaredError]
        sig { params(text: String, context: ExecutionContext, org: T::Boolean, declaring_repo: T.proc.returns(String)).returns(RoleResolver::Resolution) }
        def named_role_selection(text, context, org, declaring_repo)
          project = context.project
          entry = RunnerRole::Address.spelled?(text) ? nil : project&.runner_roles&.fetch(text, nil)
          if org && entry.is_a?(RunnerRole::Reference)
            raise ArgumentError,
              "runner role '#{text}' is referenced from #{entry.declaring_repo} — an org pool is declared and registered by " \
                "its owner (`dev runner register #{ORG_FLAG} #{ROLE_FLAG} #{entry.address}`, from any directory); a referenced " \
                "role is this repo's own lane — drop #{ORG_FLAG}"
          end

          selection = @role_resolver.resolve(text, project: project, checkout_repo: declaring_repo)
          if org && !selection.role.org_scoped?
            raise ArgumentError,
              "runner role '#{selection.role.name}' is its repo's — a role enrolls at the org only in a group pinned to its " \
                "project's workflows (group: + workflows: in dev.yml) — drop #{ORG_FLAG}"
          end

          selection
        end

        # A thunk that computes once and answers the same thereafter.
        #
        # @yieldreturn [String]
        # @return [Proc]
        sig { params(blk: T.proc.returns(String)).returns(T.proc.returns(String)) }
        def memoized(&blk)
          value = T.let(nil, T.nilable(String))
          -> { value ||= blk.call }
        end
      end
    end
  end
end
