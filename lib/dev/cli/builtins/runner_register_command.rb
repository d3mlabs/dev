# typed: strict
# frozen_string_literal: true

require "dev/cli/command"
require "dev/deps/lockfile_store"
require "dev/enrolled_runner"
require "dev/fleet/host_record"
require "dev/job_identity"
require "dev/lifecycle/project_version"
require "dev/operator_access"
require "dev/cli/project_manifest"
require "dev/cli/role_resolver"
require "dev/runner_discovery"
require "dev/runner_family/id"
require "dev/runner_host"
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
require "dev/version"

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
      #   dev runner register --role agent       # a declared role with a group: the org pool, in its group;
      #                                          # a role dev.yml references (from: another project): this repo's lane
      #   dev runner register --role d3mlabs/ai-flow:agent         # a role by address, from any directory
      #   dev runner register --org --labels ue-engine --group ue-hosted   # a human's pool at the org
      #   dev runner register --org --role agent --labels ai-build --group agents   # dev's builtin agent: confined, the pool's labels
      #
      # A role is what `--role` names (RoleResolver): an address,
      # `owner/repo:name[@ref]`, read from that project's dev.yml at its
      # series tag and bound as the project's own role; or a name in the
      # checkout's `runner_roles:` — its own declaration, or a `from:`
      # reference, an alias for the address. `--role agent --labels …` is
      # dev's builtin agent (RunnerRole.agent): confined, declared by no
      # project, its labels the pool's — as `--labels` alone is the
      # builtin build host.
      #
      # Scope is the declaration's (plans#95), never the directory's: a
      # role with a `group:` registers at its project's org, in that group
      # — pinned as the group's owner pinned it, the fleet's pools file
      # (plans#105) — from the
      # declaring checkout or by address from anywhere; a reference is the
      # referencing repo's own lane; a role without a group, and a build
      # host, are the repo's. `--repo a/b` makes any role a/b's lane. `--org`
      # is read for a build host alone (`--labels`, a human's `--group`),
      # where no declaration exists to derive from; beside any role it is
      # refused (ScopeContradictionError): the declaration fixes the scope,
      # so the flag says nothing a grouped role does not, and contradicts
      # a reference or an ungrouped role. An org pool's repo is the declaring project's: its org
      # holds the group, and the registration admits that project to it —
      # no other: another repo's access is `dev runner grant`'s, and
      # `--org --repo` is refused naming it. A
      # repo owned by a user account has no org: a grouped role declared
      # there, and `--org` there, are refused. Any role at a public repo
      # at repo scope is refused (Reach::ExposedError; a lane in another
      # project's role as PublicLaneError, naming the grant). `--slots N`
      # enrolls N runners with the same labels; re-running keeps the count
      # it finds, a smaller N retires the surplus after asking. A family
      # is `(scope, host, role)`, and register sizes, amends and retires
      # only the family it was asked for.
      #
      # The order of work: the operator's gh login is probed; the host is
      # converged as `dev runner up` converges it (RunnerHost: the engine,
      # the Linux runner user, the WSL side, and the confined identity —
      # RunnerRole::Confinement::USER, one name on every host — when a role
      # at hand is confined, this one included); then the enrollment. An existing enrollment at the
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
      # role's address and the ref it was read at, the confined identity
      # when the role has one. The operator's view is docs/runners.md.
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

        # `--org` beside a role, whose scope the declaration already fixes
        # — at the org for a grouped role (the flag says nothing), at the
        # repo for a reference (the lane is the repo's; the pool is the
        # owner's) or a role without a group (nothing fixes an org slot's
        # reach) — or beside a repo no org holds. An ArgumentError: a usage
        # refusal at the CLI boundary.
        class ScopeContradictionError < ArgumentError; end

        # A grouped role whose project a user account owns: the declaration
        # names a runner group, and a user account has none to hold it.
        class UserAccountGroupError < ArgumentError; end

        # A lane at a public repo in another project's role: a repo-scoped
        # runner there would take an approved fork PR's workflow, and the
        # public repo's way to the role is the pool, through `dev runner
        # grant`. An ArgumentError: a usage refusal at the CLI boundary.
        class PublicLaneError < ArgumentError; end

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
        YES_FLAG = "--yes"

        # The host's enrollments at a scope by slot: the dirs enrolled under
        # each slot's name (one is the steady state; more are `--replace`
        # leftovers).
        SlotMap = T.type_alias { T::Hash[Integer, T::Array[Dev::RunnerDiscovery::Enrollment]] }

        # Builds the RunnerSetup for the resolved config, the repo the
        # registration is for (derived once here, so the setup asks gh for
        # no checkout — there may be none) and the scope, speaking on the
        # context's Ui; injected so tests can observe the wiring without
        # touching gh or the host.
        RunnerSetupFactory = T.type_alias do
          T.proc.params(
            config: RunnerSetupConfig,
            repo: String,
            org: T::Boolean,
            runner_user: T.nilable(Dev::RunnerUser),
            ui: Ui,
          ).returns(Dev::RunnerSetup)
        end

        # The host rule: the runner user for this host (nil off Linux), as
        # the host resolves it — read here only to spell the by-hand
        # commands in the usage; the convergence is the RunnerHost's.
        RunnerUserFactory = T.type_alias { Dev::RunnerHost::RunnerUserFactory }

        # Builds the host convergence `dev runner up` runs, speaking on the
        # Ui: register's first step; injected for tests.
        RunnerHostFactory = T.type_alias { T.proc.params(ui: Ui).returns(Dev::RunnerHost) }

        # The checkout's lock, as a referenced role is resolved over it; injected for tests.
        PinsReader = T.type_alias { T.proc.params(root: Pathname).returns(T::Array[Dev::Deps::Dependency]) }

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
            host_records: Dev::Fleet::HostRecord::Store,
            runner_setup_factory: RunnerSetupFactory,
            repo_resolver: RepoResolver,
            discovery: Dev::RunnerDiscovery,
            registry: T.untyped,
            teardown: Dev::RunnerTeardown,
            runner_user_factory: RunnerUserFactory,
            runner_host_factory: RunnerHostFactory,
            pins_reader: PinsReader,
            groups: T.nilable(Dev::RunnerGroups),
            refresher: Dev::OperatorAccess::Refresher,
            retired_hook_factory: RetiredHookFactory,
            job_token_factory: JobTokenFactory,
            role_resolver: RoleResolver,
            registration_writer_factory: RegistrationWriterFactory,
          ).void
        end
        def initialize(
          # The fleets this host joined (dev#1208): the name the fleet gave
          # it names the slots register enrolls, the hostname otherwise.
          host_records: Dev::Fleet::HostRecord::Store.new,
          runner_setup_factory: ->(config, repo, org, runner_user, ui) {
            Dev::RunnerSetup.new(
              config:, repo:, org:, as_user: runner_user&.name, home: runner_user&.home, path: runner_user&.path,
              host_name: host_records.host_name&.to_s, ui:,
            )
          },
          repo_resolver: ->(override) { override || Dev::RunnerSetup.current_repo },
          discovery: Dev::RunnerDiscovery.new,
          # The GitHub boundary (#find/#amend!); T.untyped so tests fake it.
          registry: Dev::RunnerRegistry.new,
          # `dev runner unregister`'s implementation, for superseded enrollments.
          teardown: Dev::RunnerTeardown.new,
          # The host rule (Linux: a runner user; elsewhere nil), for the usage.
          runner_user_factory: ->(ui) { Dev::RunnerUser.for_host(ui: ui) },
          # `dev runner up`'s implementation, this host's seams at their defaults.
          runner_host_factory: ->(ui) { Dev::RunnerHost.new(ui: ui, runner_user_factory: runner_user_factory, discovery: discovery) },
          pins_reader: ->(root) { Dev::Deps::LockfileStore.new(dir: root).read.pins },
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
          @repo_resolver = repo_resolver
          @discovery = discovery
          @registry = registry
          @teardown = teardown
          @runner_user_factory = runner_user_factory
          @runner_host_factory = runner_host_factory
          @pins_reader = pins_reader
          @retired_hook_factory = retired_hook_factory
          @job_token_factory = job_token_factory
          @role_resolver = role_resolver
          @registration_writer_factory = registration_writer_factory
        end

        # The summary line, then what the operator needs at the prompt: who
        # does what in a registration, the Linux runner-user rule, the one
        # login command, the examples. The by-hand commands spell the
        # runner user as this host resolves it (RunnerUser.for_host: the
        # prefix's owner after a hand-over), so what `--help` prints is
        # what to type on *this* host; off Linux the rule's default stands
        # in, since the text describes the Linux rule. The user is named
        # here, never converged: its Ui is spoken to by nothing, and is the
        # usage's own sink, stdout.
        sig { override.returns(String) }
        def desc
          usage_ui = NoUi.new(out: $stdout)
          runner_user = @runner_user_factory.call(usage_ui) ||
            Dev::RunnerUser.new(name: Dev::RunnerUser::DEFAULT_NAME, ui: usage_ui)
          <<~DESC
            Enroll this host as a self-hosted runner in a role, converging its contracts

            Converges the host (`dev runner up`: engine, host rule, the confined identity when a
            role at hand is confined), then enrolls — or amends an existing enrollment's labels in place.
            Re-running is the idempotent no-op and the drift repair.

            A registration declares the ROLE its slots play; labels, group, scope, name
            and directory derive from it.

              build host    the default: bare register advertises the repo's own label,
                            --labels a custom set; no group, not confined. The repo's,
                            unless --org makes --labels a human's pool (--group).
              agent         dev's other builtin, enrolled with --role agent --labels <labels>:
                            confined — its work step runs as `#{RunnerRole::Confinement::USER}` —
                            the slot shape `dev agent run` and `dev plan build-node` need of a
                            host. Declared by no project: its labels are the pool's, as are
                            its --org and --group; a fleet's pools file names it `role: agent`
                            with `labels:`, and `dev runner apply` enrolls it this way.
              <dev.yml>     a role this repo declares under runner_roles:, enrolled with
                            --role <name>. Its labels, and `confined: true` — its work
                            step runs as a separate non-admin identity,
                            `#{RunnerRole::Confinement::USER}` on every host. Which
                            workflows may use a pool's runners is the fleet owner's, in
                            the fleet repo's pools file (`workflows:` under the group),
                            never the role's. A role with a `group:` (read for one
                            release) is the org's pool, in that group; one without is
                            the repo's.
              <address>     any project's declared role, from any directory, enrolled
                            with --role owner/repo:<name> (d3mlabs/ai-flow:agent). The
                            declaration is read from that repo's dev.yml at its series
                            tag — v<major> of the VERSION on its default branch, the ref
                            a caller workflow names — so the slots are
                            held against the released contract; @<ref> on the address
                            reads an unreleased one (d3mlabs/ai-flow:agent@main). A
                            grouped role's pool is its project's org's, wherever the
                            command runs; the project's own repo is admitted to it.
              <reference>   a role this repo's runner_roles: references from another
                            project (`agent: { from: d3mlabs/ai-flow }`), enrolled with
                            --role <name> as this repo's own lane: an alias for the
                            address d3mlabs/ai-flow:agent, read at the series this
                            checkout's lock pins the project at (@v1 for a lock at 1.x —
                            the tag this repo's workflows call), at the project's own
                            series when the lock pins nothing from it. No group — a repo
                            has none, and the org pool the declaration names is its
                            owner's (registered by address). The slots run this
                            checkout, which installs the tool.

            Each slot's record (.dev-registration) keeps the role's address and the ref
            it was read at, and the confined identity when the role has one, beside the
            run as typed, so `dev runner status` holds the slot against the same
            declaration wherever it runs.

            A slot's jobs run the checkout they are given, whatever the role; a tool
            the checkout depends on (a `gh` pin in its dependencies.rb) is installed
            from its lock by the job's own `dev up`, which puts the tree's bin on the
            project PATH. Register records nothing about what a slot runs. A slot
            enrolled by dev 0.9.x carries a job-started hook in its runner dir
            (.env: #{Dev::RetiredJobHook::HOOK_ENV}, #{Dev::RetiredJobHook::STREAM_ENV}; #{Dev::RetiredJobHook::SCRIPT}) that installed a
            deployed head before each job: re-running register removes it and bounces
            the service once (this release's migration); `dev runner status` names a
            leftover as drift until then.

            Scope is the declaration's, not the directory's. A role with a group:
            registers at its project's org, in that group (the group carries the
            workflow pin) — from the declaring checkout or by address from anywhere. A
            referenced role and a role without a group are the repo's: its jobs through
            any of its workflows, no runner group (a repo has none). --org beside any
            role is refused: the declaration fixes the scope, so the flag says nothing a
            grouped role does not and contradicts the other two. A build host is the repo's unless --org makes --labels a human's
            pool, in --group (Default otherwise) — the one registration with no
            declaration to derive from. --repo a/b enrolls a/b's own lane in any role:
            a declared role keeps its own project's shape, the slots are a/b's, at the
            repo. A repo's own lane in another project's role is that repo's to declare,
            as a reference in its dev.yml (`agent: { from: d3mlabs/ai-flow }`), and to
            register from its own checkout with --role; --repo is the fallback for a
            repo that declares nothing. --repo beside --org is refused: a repo's access
            to an org pool is `dev runner grant <owner/repo> --role <address>`, not a
            registration. A repo owned by a user account has no org: a
            grouped role declared there, and --org there, are refused. --role x with no
            declaration, or together with --labels (the builtin agent excepted, whose
            labels --labels gives), is refused; so is any role at repo
            scope for a PUBLIC repo, since any of its workflows — a fork PR's included —
            could then run on this host: a public repo reaches another project's role
            through its org pool alone, and the refusal names the `dev runner grant`
            that admits it.

            Runner names are <hostname>-<role>[-n] (JPSFF-agent, JPSFF-agent-2, beside
            JPSFF-orchestrator…), the bare hostname for a build host; dirs are
            actions-runner-<role>[-n]. A family already enrolled keeps its names. Which
            role an enrollment plays is read from GitHub's labels, or for one GitHub
            has lost from the pool its .runner record names — never from its name or dir.

            --dir <an existing dir> re-enrolls that dir in place: its service and
            registration are removed and remade there, and its _work — the job
            checkout and, on a build host, the build state the workflow keeps in it
            (`clean: false`) — is kept and reused. That is the one warm path: the
            state is bound to its absolute path, so an mv of _work is cold, and `dev
            runner unregister` removes _work with the enrollment. Re-enrolling or
            renaming a slot warm is `register --dir <its dir> [--name <new name>]`,
            never unregister then register.

            Concurrency is the runner layer's: a self-hosted runner runs one job at a
            time, so a host that should run N jobs at once at a scope enrolls N slots
            (--slots N) — <name>, <name>-2 .. <name>-N, one dir and service each, the
            same labels on all. Re-running keeps the size it finds; a smaller --slots
            retires the surplus (asked first). Which repos may use an org host's slots is
            their runner group, and the repo this registration is for — the declaring
            project's for a grouped role, the checkout's for a human's pool — is
            admitted to it; every other repo's access is `dev runner grant <owner/repo>
            --role <address>` (`<org>:<group>`, the group's id, for a human's pool), from anywhere. A
            role's group is the fleet's: pinned to the workflows its pools file admits,
            at their projects' series — nothing
            to remember; a selected group's selection is each repo's build concurrency
            on the host, so admission is deliberate, and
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
              you (gh auth)         mints the registration token — repo admin, or admin:org at the org
              the runner user       owns the enrollment: the dir, config.sh's record, and the gh login
                                    every job on this host fetches private dependencies with
              root (sudo)           installs the service unit
            and a job writes to its own repo with its GITHUB_TOKEN, never with a host login.
            Your login is probed first — the call the registration will make (the org's
            runner groups at the org; the repo's runners otherwise) — before sudo or brew
            run: refused, register names what it needs that for and the classic-scope
            fix, offers `gh auth refresh -h github.com -s admin:org` (or -s repo) at a
            terminal, and stops otherwise.

            The host comes first: register's first step is `dev runner up` — the engine
            the checkout pins, the Linux runner user (`#{runner_user.name}` here), the WSL
            side inside a WSL2 distro, and every job identity a role at hand declares —
            so a host `dev runner up` already converged has nothing left
            for register to refuse. What that step converges, and what it asks for (the
            runner user's gh login, a WSL restart), is `dev runner up --help`'s to tell;
            `dev runner status --check` names it as the remedy when a host fact drifts.
            An enrollment running as anyone but the runner user is drift: register offers
            to retire it and enroll fresh as the runner user. On macOS the enrollment is
            yours (a per-user LaunchAgent). Your gh login lives in the keychain, which a
            job spawned by launchd cannot read, so on a Mac the jobs' credential is
            #{Dev::JobGhToken::KEY} in each slot's #{Dev::JobGhToken::ENV_FILE} (the runner exports it to every job):
            register asks for the same machine user's token the first time a slot lacks
            it, checks it through gh, writes it (owner-only) and bounces the service; `dev
            runner status` names a slot without it. Headless it prints the lines to add
            and stops.

            A role declaring `confined: true` has a work step that runs as a separate
            non-admin identity, not as the user whose service runs the job: every job
            has a step that owns the host (`dev up` installs the lock through the runner
            user's brew and docker), so a confined role's job is that converge step
            followed by a confined work step (an agent). The declaration says only that
            the step exists; the identity is `#{RunnerRole::Confinement::USER}` on every host — neither the
            declaration nor the host names it, as neither names the runner user — so a
            confined role's record, its sudoers drop-in and `dev runner status`'s reading
            of them are the same thing everywhere. The retired `job_identity:` key is
            refused when the dev.yml is read, naming `confined: true`.

            After the ceremony, a confined role gets its per-slot facts: the
            `_work` tree group-writable, and the service env naming the user, the group
            and the slot (#{JobIdentity::AGENT_USER_ENV}, #{JobIdentity::AGENT_GROUP_ENV},
            #{JobIdentity::RUNNER_SLOT_ENV}) under a 002 umask — a LaunchAgent plist on a Mac, a systemd unit
            drop-in on Linux; on a Linux host whose checkout pins an image the env says
            #{JobIdentity::AGENT_SPAWN_ENV}=#{JobIdentity::CONTAINER_SPAWN} in place of the user, since the project's container is the
            identity there. The one service bounce register makes is this slot's own.

            Examples:
              dev runner register                      # this repo's build host: repo scope, label = the repo name, named <hostname>
              dev runner register --labels ue-engine   # a build host with custom capabilities
              dev runner register --role ue-farm       # a role this repo's dev.yml declares without a group: at the repo
              dev runner register --role agent         # from ai-flow's checkout, its grouped agent role: at the org, in its group, named <hostname>-agent
              dev runner register --role agent --slots 3       # three jobs at once
              dev runner register --role d3mlabs/ai-flow:agent --slots 3   # the same, from any directory, the role read at ai-flow's series tag
              dev runner register --role agent --slots 2       # from a checkout referencing ai-flow's agent: this repo's own lane, no group
              dev runner register --role d3mlabs/ai-flow:agent --repo d3mlabs/snappy   # snappy's lane, for a repo that declares nothing
              dev runner register --org --labels ue-engine --group ue-hosted   # a human's pool
              dev runner register --org --role agent --labels ai-build --group agents --slots 2   # dev's builtin agent, confined, in a human's group
          DESC
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(ORG_FLAG, desc: "with --labels: a human's pool at the repo's org (needs admin:org), in --group, instead of this repo's build host — a builtin agent's too (--role agent --labels). Never beside a declared role: its scope is its declaration's — a role with a group: is the org's, a reference or an ungrouped role the repo's"),
            Cli::Flag.new(ROLE_FLAG, takes_value: true, desc: "what the slots are for: a role by address, owner/repo:<name>[@ref] (read from that project's dev.yml at its series tag), a name this checkout's dev.yml declares or references (from: another project) under runner_roles: (named <host>-<role>), or `agent` with --labels: dev's builtin confined agent; default: this repo's build host"),
            Cli::Flag.new(LABELS_FLAG, takes_value: true, desc: "comma-separated labels for a build host, or for the builtin agent beside --role agent; default: the repo's name"),
            Cli::Flag.new(SLOTS_FLAG, takes_value: true, desc: "how many jobs this host runs at once at this scope: N runners, <name>, <name>-2 .. <name>-N; default: what is enrolled, else 1"),
            Cli::Flag.new(GROUP_FLAG, takes_value: true, desc: "--org --labels: the runner group a human's pool joins (made once in the org's settings); a declared role's group is its own; default: #{DEFAULT_GROUP}"),
            Cli::Flag.new(DIR_FLAG, takes_value: true, desc: "the runner directory (one slot); default: actions-runner-<role> under the enrollment owner's home (a build host: -<first label>), -<n> per further slot. An existing dir is re-enrolled in place, its _work — the job checkout and its build state — kept and reused: the warm way to re-enroll or rename a slot (`dev runner unregister` removes _work; the state is bound to its path, so an mv is cold)"),
            Cli::Flag.new(NAME_FLAG, takes_value: true, desc: "the runner's name on GitHub (slot 1; further slots are <name>-<n>); default: <hostname>-<role>, the bare hostname for a build host. A name another family holds at the scope is refused, never replaced"),
            Cli::Flag.new(REPO_FLAG, takes_value: true, desc: "enroll owner/repo's own lane instead of the enclosing checkout's: the slots are that repo's, in the role's shape, whatever the role. Never beside --org: a repo's access to an org pool is `dev runner grant`"),
            Cli::Flag.new(YES_FLAG, desc: "answer yes without asking: unregister superseded enrollments and surplus slots, leave the org's pool"),
          ]
        end

        # Converge, then enroll (or amend) every slot, then the steps the
        # enrollment enables.
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          # Parsed first for its refusal: a spelling that names a repo but
          # is not an address stops register before anything is asked.
          role_address(args)
          override = args.value(REPO_FLAG)
          # gh asked once per repo it is asked about: the checkout's (nil),
          # or `--repo`'s echoed back. Asked after the usage checks, so a
          # bare --org is told what it is missing rather than what gh could
          # not resolve.
          resolved = T.let({}, T::Hash[T.nilable(String), String])
          repo_of = T.let(->(name) { resolved[name] ||= @repo_resolver.call(name) }, T.proc.params(name: T.nilable(String)).returns(String))
          selection = select_role(args, context, -> { repo_of.call(override) }, -> { repo_of.call(nil) })
          org = resolve_org(args, selection)
          role = scoped(selection.role, args, org: org)
          # The one-release read — a role's `group:` — says so once, up
          # front; the placement is the declaration's as bound, whichever
          # scope this registration lands at.
          notices = [selection.role.placement_notice].compact
          notices.each { |notice| context.ui.note("{{!}} #{notice}") }
          # The one repo derivation — the repo this registration is for —
          # the operator pre-flight, the reach and the group's access all
          # read: `--repo`'s; else, for an org pool or outside a checkout,
          # the declaring project's — the repo the role is bound to, which
          # the `--role` address names, or the pin a fleet's plan reads it
          # from (the pool is the declaring project's; outside a checkout
          # nothing else names one); else the checkout's.
          declaring = selection.role.address
          repo = repo_of.call(override || (declaring && (org || context.project.nil?) ? declaring.repo : nil))
          repository = @registry.repository(repo)
          refuse_user_account!(repository, role) if org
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
          # GitHub holds is `dev runner status`'s. A public repo's lane in
          # a role that has a pool is refused first, naming the grant.
          refuse_public_lane!(repository, selection, org: org)
          role.expected_reach(Dev::Reach::Target.new(repo: repo, public: repository.public?, org_scoped: org))

          # `dev runner up`, as the first step: the engine, the host rule
          # (who the enrollment belongs to), the WSL side, and every job
          # identity a role at hand declares — this role's among them, so a
          # converged host has nothing left for register to refuse. The
          # role's identity is what the per-slot steps below need.
          converged = @runner_host_factory.call(context.ui).converge!(
            checkout: checkout_at_hand(context),
            job_identities: job_identities_at_hand(context, role),
          )
          runner_user = converged.runner_user
          confined_as = role.confinement.user
          identity = confined_as && converged.identities.fetch(confined_as)

          setup = @runner_setup_factory.call(config, repo, org, runner_user, context.ui)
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
          enrollments, _others = partition_family(at_scope, known, role, org: org)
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
          # slot was enrolled against — where, at which ref, at which
          # version of the declaring project (SlotRegistration). A build
          # host's record names no role, however `--role build-host` spelled
          # it: one shape per builtin, whatever the run typed.
          registration = Dev::SlotRegistration.new(
            checkout: context.project&.root&.to_s, repo: repo, org: org, role: role.build_host? ? nil : args.value(ROLE_FLAG),
            repo_given: !args.value(REPO_FLAG).nil?, confined_as: confined_as, dev_version: Dev::Version.current,
            role_address: selection.address&.without_ref, role_ref: selection.ref, role_version: selection.version,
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
              slot_setup = @runner_setup_factory.call(slot_config, repo, org, runner_user, context.ui)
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

        # The enclosing checkout as the host convergence reads it: its root,
        # its engine hint, whether its lock pins an image; nil outside one.
        #
        # @param context [ExecutionContext]
        # @return [Dev::RunnerHost::Checkout, nil]
        sig { params(context: ExecutionContext).returns(T.nilable(Dev::RunnerHost::Checkout)) }
        def checkout_at_hand(context)
          project = context.project
          return nil unless project

          Dev::RunnerHost::Checkout.new(
            root: project.root,
            engine: project.engine,
            containerized: project.project_images.containerized?,
          )
        end

        # The job identities the host convergence is asked for: the
        # confined identity when a role the checkout declares is confined,
        # or the registered role is (a reference's confinement is read from
        # its declaring repo, which the checkout does not declare).
        #
        # @param context [ExecutionContext]
        # @param role [Dev::RunnerRole] the role being registered
        # @return [Array<String>]
        sig { params(context: ExecutionContext, role: RunnerRole).returns(T::Array[String]) }
        def job_identities_at_hand(context, role)
          declared = Dev::RunnerHost.declared_identities(context.project&.runner_roles || {})
          (declared + [role.confinement.user].compact).uniq
        end

        # Who may use the slots: the repo this registration is for — the
        # declaring project's for a grouped role, the checkout's for a
        # human's pool, the same derivation as the org and the label — is
        # admitted to their group; any other repo's access is `dev runner
        # grant`'s. Slots naming no group sit in GitHub's Default, so that
        # is the group converged for them.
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
        # families'. A family is `(scope, group, role)` — the id
        # (RunnerFamily::Id) one `register` enrolls under. A human's pool
        # at an org (`--org --labels … --group`) is keyed by its group
        # alone: the enrollments in the group are the family whatever
        # labels they advertise — a second `--labels` set into the same
        # group amends the family's labels in place — and two pools in
        # two groups are two families with a label in common or not. Any
        # other role's enrollment — the builtin agent's included, whose
        # labels are the pool's and may share a group with a build host's
        # — GitHub still lists is this role's when the
        # role claims its labels (RunnerRole#claims?): they share a label
        # with the role's — drift within the family is amended in place;
        # a set with nothing in common is another role's family. One
        # GitHub has lost is told by the pool its own `.runner` record
        # names: this role's pool is this family's; Default (a
        # registration placed in no group) is any role's to take over;
        # another role's pool is another family's. Neither the dir's name
        # nor the runner's is parsed for this. An enrollment of another
        # family is never sized, amended or retired here.
        #
        # @param enrollments [Array<Dev::RunnerDiscovery::Enrollment>] every enrollment at the scope
        # @param known [Hash{String => Runner, nil}] GitHub's record by name; nil where lost
        # @param role [Dev::RunnerRole] this family's role
        # @param org [Boolean] whether the scope is an org — where a build host's family is its group's
        # @return [[Array<Enrollment>, Array<Enrollment>]] this family's, the others'
        sig do
          params(
            enrollments: T::Array[Dev::RunnerDiscovery::Enrollment],
            known: T::Hash[String, T.nilable(Dev::RunnerRegistry::Runner)],
            role: RunnerRole,
            org: T::Boolean,
          ).returns([T::Array[Dev::RunnerDiscovery::Enrollment], T::Array[Dev::RunnerDiscovery::Enrollment]])
        end
        def partition_family(enrollments, known, role, org:)
          return enrollments.partition { |enrollment| enrollment.pool == role.pool_name } if org && role.build_host?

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

        # Whether the registration is made at the org, derived from the
        # role's declaration: a role with a pinned group of its own
        # (RunnerRole#org_scoped?) registers at the org, in that group —
        # unless `--repo` names the repo whose own lane this is; a
        # reference and an ungrouped role are the repo's; a builtin — a
        # build host, the agent with `--labels` — declared nowhere, is the
        # repo's unless `--org` makes it a human's pool. `--org` beside
        # any other role is refused: the declaration fixes
        # the scope, so beside a grouped role the flag says what the
        # declaration says (the spelling of the release before the scope
        # was derived; nothing legitimate spells it now), and beside a
        # reference or an ungrouped role it contradicts it. `--org` beside
        # `--repo` is refused first, whatever the role: the org pool is the
        # declaring project's, a repo's access to it is `dev runner
        # grant`'s, and `--repo` alone is the repo's own lane.
        #
        # @param args [Cli::ParsedArgs]
        # @param selection [RoleResolver::Resolution] the role as declared
        # @return [Boolean]
        # @raise [ScopeContradictionError] `--org` beside `--repo` or any role
        sig { params(args: Cli::ParsedArgs, selection: RoleResolver::Resolution).returns(T::Boolean) }
        def resolve_org(args, selection)
          role = selection.role
          flagged = args.flag?(ORG_FLAG)
          lane = args.value(REPO_FLAG)
          refuse_org_lane!(lane, selection) if flagged && lane
          return flagged if role.builtin?

          if role.referenced?
            return false unless flagged

            # The reference resolved at the series the lock pins; the
            # owner's own command reads at the project's series tag, so
            # the remedy spells the address bare.
            address = T.cast(T.must(selection.address).without_ref, RunnerRole::Address::AtRepo)
            raise ScopeContradictionError,
              "runner role '#{role.name}' is referenced from #{address.repo} — a reference is this repo's own lane " \
                "(`dev runner register #{ROLE_FLAG} #{role.name}`); the org pool is its owner's, registered by address " \
                "(`dev runner register #{ROLE_FLAG} #{address}`, from any directory), and this repo's access to it is " \
                "`dev runner grant <owner/repo> #{ROLE_FLAG} #{address}` — drop #{ORG_FLAG}"
          end

          unless role.org_scoped?
            return false unless flagged

            raise ScopeContradictionError,
              "runner role '#{role.name}' is its repo's — a role registers at the org only in a runner group (a pool of the " \
                "fleet's pools file; `group:` in dev.yml for one release) — drop #{ORG_FLAG}"
          end

          if flagged
            raise ScopeContradictionError,
              "runner role '#{role.name}' registers at its project's org, in group '#{T.must(role.group).name}', without " \
                "#{ORG_FLAG} — the scope is the declaration's (group: in dev.yml); #{ORG_FLAG} goes with #{LABELS_FLAG} alone, " \
                "a human's pool — drop #{ORG_FLAG}"
          end

          lane.nil?
        end

        # `--org` beside `--repo`: the spelling that admitted a repo to a
        # role's pool from a registration, refused now that `dev runner
        # grant` is the repo's access. For a role the remedy is the grant
        # by address; for a human's pool (`--org --labels`), which admits
        # the checkout's repo, the grant by the group's id
        # (`<org>:<group>`, RunnerFamily::Id).
        #
        # @param lane [String] `--repo`'s value
        # @param selection [RoleResolver::Resolution] the role as declared; a build host carries no address
        # @raise [ScopeContradictionError]
        sig { params(lane: String, selection: RoleResolver::Resolution).void }
        def refuse_org_lane!(lane, selection)
          address = selection.address
          declaring = selection.role.address
          if address && declaring
            raise ScopeContradictionError,
              "#{ORG_FLAG} beside #{REPO_FLAG} #{lane} registers nothing of #{lane}'s — the #{selection.role.name} pool is " \
                "#{declaring.repo}'s, and #{lane}'s access to it is `dev runner grant #{lane} #{ROLE_FLAG} #{address}`; " \
                "`#{REPO_FLAG} #{lane}` without #{ORG_FLAG} is #{lane}'s own lane in the role — drop one"
          end

          group_id = Dev::RunnerFamily::Id.new(scope: T.must(lane.split("/").first), group: selection.role.group&.name || DEFAULT_GROUP)
          raise ScopeContradictionError,
            "#{ORG_FLAG} makes #{LABELS_FLAG} a human's pool at the org, and #{REPO_FLAG} #{lane} names a repo's own lane at the " \
              "repo — drop one (a human's pool admits the checkout's repo; #{lane}'s access to it is " \
              "`dev runner grant #{lane} #{group_id}`)"
        end

        # A lane at a public repo in a role another project declares: a
        # reference from the public repo's checkout, or `--repo` beside an
        # address. Any repo-scoped runner at a public repo takes jobs from
        # any of its workflows, a fork PR's included, so the lane is
        # refused as a build host's is (Reach::ExposedError) — but the
        # role has a pool, and the pool is how a public repo reaches it:
        # the refusal names the grant, by address, runnable from anywhere.
        # A role the repo declares itself is its own to move into a group
        # (the reach's refusal says so), and a build host has no pool.
        #
        # @param repository [Dev::RunnerRegistry::Repository] the repo the lane is for
        # @param selection [RoleResolver::Resolution] the role as declared; a build host carries no address
        # @param org [Boolean] whether the registration is made at the org
        # @raise [PublicLaneError]
        sig { params(repository: RunnerRegistry::Repository, selection: RoleResolver::Resolution, org: T::Boolean).void }
        def refuse_public_lane!(repository, selection, org:)
          return if org || !repository.public?

          address = selection.address
          return if address.nil?

          # The declaring repo: the address's in the repo form; for a
          # pinned form, the repo the pin bound the role to.
          declaring = address.is_a?(RunnerRole::Address::AtRepo) ? address.repo : selection.role.address&.repo
          return if declaring.nil? || declaring.casecmp?(repository.full_name)

          lane = repository.full_name
          pool_address = address.without_ref
          raise PublicLaneError,
            "#{lane} is public and a lane of its own would take jobs from any of its workflows — an approved fork PR's " \
              "YAML could land on this host. A public repo reaches the #{selection.role.name} role through its org pool, " \
              "pinned to #{declaring}'s workflows: `dev runner grant #{lane} #{ROLE_FLAG} #{pool_address}` admits it, " \
              "from any directory (#{RunnerRole::SCOPE_DOC_URL})"
        end

        # An org registration at a repo no org holds: a user account has
        # no runner groups, so there is nothing to register at. For a
        # builtin the remedy is the flag; for a grouped role it is the
        # declaration, which names a group its project's owner cannot
        # hold.
        #
        # @param repository [Dev::RunnerRegistry::Repository] the repo this registration is for
        # @param role [Dev::RunnerRole] the role as it registers
        # @raise [ScopeContradictionError] `--org` for a user account's builtin
        # @raise [UserAccountGroupError] a grouped role whose project a user account owns
        sig { params(repository: RunnerRegistry::Repository, role: RunnerRole).void }
        def refuse_user_account!(repository, role)
          return unless repository.user_owned?

          owner = T.must(repository.full_name.split("/").first)
          if role.builtin?
            raise ScopeContradictionError,
              "#{owner} is a user account: it has no runner groups, so the registration is #{repository.full_name}'s — drop #{ORG_FLAG}"
          end

          raise UserAccountGroupError,
            "#{owner} is a user account: it has no runner groups to hold '#{T.must(role.group).name}', so the #{role.name} role " \
              "cannot register at the org its declaration names — declare the role without group: for " \
              "#{repository.full_name}'s own slots, or move the repo into an organization (#{RunnerRole::SCOPE_DOC_URL})"
        end

        # The address `--role` spells, when it spells one rather than a
        # name — parsed first, since outside a checkout its repo is the
        # repo the registration is for. The pinned form names no repo and
        # is the resolver's to refuse (select_role runs before the repo is
        # derived), so it reads as no address here.
        #
        # @param args [Cli::ParsedArgs]
        # @return [Dev::RunnerRole::Address::AtRepo, nil] nil without `--role`, with a bare name, or with the pinned form
        # @raise [Dev::RunnerRole::Address::MalformedAddressError] a spelling that names a repo but is not an address
        sig { params(args: Cli::ParsedArgs).returns(T.nilable(RunnerRole::Address::AtRepo)) }
        def role_address(args)
          text = args.value(ROLE_FLAG)
          return nil unless text && RunnerRole::Address.spelled?(text)

          address = RunnerRole::Address.parse(text)
          address.is_a?(RunnerRole::Address::AtRepo) ? address : nil
        end

        # The role this registration declares, by precedence: `--role` with
        # `--labels` naming one of dev's builtins (`--role agent --labels
        # …`: the confined agent with the pool's labels, in a human's
        # `--group` at the org — RunnerRole.builtin), `--role` alone (an
        # address, or a name the checkout's dev.yml declares or references
        # under `runner_roles:` — RoleResolver; anything else is refused
        # naming the three spellings, a builtin's bare name the `--labels`
        # it takes), `--labels` (a build host with those capabilities, in
        # a human's `--group` at the org), else the repo's build host with
        # the repo's GitHub name, lowercased, as label (Dev::EnrolledRunner).
        # Bare --org is a usage error: a human's pool has nothing to derive
        # its labels from. So is bare register outside a project. `--role x
        # --labels y` is refused for any other role: its labels are its
        # declaration's. A declaration — the checkout's, or the one at an
        # address — is bound to its own project's repo and series: its
        # workflow pins are the project's, whichever repo the registration
        # serves; a reference is read at the address it aliases, as the
        # shape a lane borrows. Where the role registers is resolve_org's.
        #
        # @param args [Cli::ParsedArgs]
        # @param context [Dev::Cli::ExecutionContext]
        # @param label_repo [Proc] derives the repo a build host's label is the name of (`--repo`'s, else the checkout's), asked only then
        # @param checkout_repo [Proc] derives the enclosing checkout's repo — the one a declared role binds to
        # @return [RoleResolver::Resolution] the role as declared, with its address and the ref read; a builtin with neither
        # @raise [ArgumentError] on an underivable or contradictory request
        # @raise [Dev::EnrolledRunner::MalformedRepoError] when the repo (`--repo`) is not an owner/repo
        # @raise [Dev::RunnerSetup::Error] when gh cannot resolve the checkout
        # @raise [Dev::RunnerRole::DeclarationError] when a declared role cannot be (RunnerRole.declared)
        # @raise [Dev::RunnerRole::Reference::PinNamesNoSeriesError] a reference whose project the lock pins at a version of no series
        # @raise [RoleAddressLoader::NoSeriesError] an address of a project with no series tag to read at
        # @raise [RoleAddressLoader::QueryError] an address or reference whose declaration cannot be read
        # @raise [RoleAddressLoader::NotDeclaredError] an address or reference the declaring project does not declare
        sig do
          params(
            args: Cli::ParsedArgs, context: ExecutionContext, label_repo: T.proc.returns(String), checkout_repo: T.proc.returns(String),
          ).returns(RoleResolver::Resolution)
        end
        def select_role(args, context, label_repo, checkout_repo)
          named_role = args.value(ROLE_FLAG)
          explicit = args.value(LABELS_FLAG)
          group = args.value(GROUP_FLAG)
          if named_role && !(explicit && RunnerRole::BUILTIN_NAMES.include?(named_role))
            raise ArgumentError, "#{ROLE_FLAG} #{named_role} declares the labels — drop #{LABELS_FLAG}" if explicit

            return @role_resolver.resolve(named_role, project: context.project, checkout_repo: checkout_repo)
          end

          role = if explicit
            labels = explicit.split(",").map(&:strip)
            RunnerRole.builtin(name: named_role || RunnerRole::BUILD_HOST_NAME, labels: labels, group: group && RunnerGroupContract.new(name: group))
          else
            if args.flag?(ORG_FLAG)
              raise ArgumentError,
                "a human's pool has no labels to derive — pass --labels (in #{GROUP_FLAG} <name>); a role's scope is its " \
                  "declaration's: #{ROLE_FLAG} <name> (a role this checkout's dev.yml declares) or #{ROLE_FLAG} owner/repo:<name> " \
                  "(a role by address) registers a grouped role at the org without #{ORG_FLAG}"
            end
            if context.project.nil?
              raise ArgumentError,
                "the repo label derives from the enclosing checkout (which also sizes the engine) — " \
                  "run inside one or pass --labels"
            end
            RunnerRole.build_host(labels: [Dev::EnrolledRunner.for(label_repo.call).label])
          end
          RoleResolver::Resolution.new(role: role, address: nil, ref: nil, version: nil)
        end

        # The role as it registers at the scope resolve_org derived: at
        # the repo, without its group — a repo has no runner groups for
        # config.sh to name (RunnerRole#at_repo_scope). `--group` is a
        # human's pool's (`--org --labels`, a builtin's), or the role's
        # own group spelled out: a builtin's without `--org`, a role's
        # that has none, or another name than the role's are refused.
        #
        # @param role [Dev::RunnerRole] the role as declared
        # @param args [Cli::ParsedArgs]
        # @param org [Boolean] whether the registration is made at the org
        # @return [Dev::RunnerRole]
        # @raise [ArgumentError] `--group` where no group is the role's to join
        sig { params(role: RunnerRole, args: Cli::ParsedArgs, org: T::Boolean).returns(RunnerRole) }
        def scoped(role, args, org:)
          group = args.value(GROUP_FLAG)
          if group
            if role.builtin? && !org
              raise ArgumentError, "runner groups partition an org's runners — #{GROUP_FLAG} goes with #{ORG_FLAG} --labels"
            end
            if !role.builtin? && role.group.nil?
              raise ArgumentError,
                "the #{role.name} role sits in no runner group (its declaration names none; a repo's lane has none) — drop #{GROUP_FLAG} #{group}"
            end
            if !role.builtin? && group != T.must(role.group).name
              raise ArgumentError,
                "the #{role.name} role sits in the '#{T.must(role.group).name}' runner group (its pool) — drop #{GROUP_FLAG} #{group}"
            end
          end

          org ? role : role.at_repo_scope
        end
      end
    end
  end
end
