# typed: strict
# frozen_string_literal: true

require "pathname"
require "stringio"
require "dev/cli/target_demand"
require "dev/cli/target_dispatcher"
require "dev/cli/target_listing"
require "dev/cli/target_selector"
require "dev/cli/builtin_executor"
require "dev/cli/builtins"
require "dev/cli/channel_binder"
require "dev/cli"
require "dev/cli/command"
require "dev/cli/command_executor"
require "dev/cli/command_parser"
require "dev/cli/command_repository"
require "dev/cli/cross_edge_check"
require "dev/cli/command_runner"
require "dev/cli/command_service"
require "dev/cli/dependency_service"
require "dev/cli/deploy_selector"
require "dev/cli/deps_placement_check"
require "dev/deps/carried_workflows"
require "dev/deps/dependency_manifest_store"
require "dev/deps/gem_target"
require "dev/deps/install_stamp"
require "dev/deps/installer"
require "dev/deps/integration_needs"
require "dev/deps/local_store"
require "dev/deps/lockfile_service"
require "dev/deps/lockfile_store"
require "dev/deps/pin_service"
require "dev/deps/registry"
require "dev/deps/resolver"
require "dev/cli/dispatch_resolver"
require "dev/coverage"
require "dev/cli/fleet_host_reader"
require "dev/environment_image"
require "dev/fleet/locked_roles"
require "dev/cli/execution_context"
require "dev/cli/global_catalog"
require "dev/cli/group_executor"
require "dev/cli/host_rule"
require "dev/lifecycle"
require "dev/linux_data_root_provisioner"
require "dev/platform"
require "dev/wsl_host"
require "dev/wsl_runner_host"
require "dev/cli/lifecycle_executor"
require "dev/cli/lock_installer"
require "dev/cli/overridden_executor"
require "dev/cli/placement"
require "dev/cli/placement_binder"
require "dev/project_container"
require "dev/cli/project_executor"
require "dev/cli/project_manifest"
require "dev/cli/project_manifest_loader"
require "dev/cli/project_publishers"
require "dev/cli/remote_dispatches"
require "dev/cli/role_archive_loader"
require "dev/cli/transport"
require "dev/runner_host"
require "dev/runner_registry"
require "dev/runner_setup"
require "dev/runner_user"

module Dev
  module Cli
    # The application service behind bin/dev, and the composition root of the
    # command onion: assemble the ExecutionContext, wire the service graph
    # (the command tree under its root node), make one call into
    # CommandService with argv, and map rescues to exits at the CLI boundary.
    #
    # The Runner is project-optional: with no enclosing dev.yml it still runs,
    # over the projectless tree (`up`, `runner`, the global commands) and a
    # context with no project half. Which commands exist is a registration
    # concern owned here; whether a command handles a missing project is the
    # command's own business logic.
    class Runner
      extend T::Sig

      # The root usage's closing line inside a project.
      # The root listing already shows every command with its description, so
      # the closing line points into the tree rather than repeating rows.
      PROJECT_EPILOGUE = "Run 'dev help <command>' for a command's usage."
      # …and outside one: the real gap is the missing dev.yml.
      PROJECTLESS_EPILOGUE = "Run dev inside a project that defines a dev.yml to see its commands."

      # A channel with its protocol's placement — nil when the lock could not
      # place it at load.
      class BoundChannel < T::Struct
        const :channel, Lifecycle::Channel
        const :placement, T.nilable(Placement)
        # Why the channel cannot ship: a declared channel with no protocol.
        # It lists; `deploy <channel>` refuses with this; nothing else is
        # affected.
        const :fault, T.nilable(ChannelBinder::Fault), default: nil
      end

      # What binding the lock yields: the project commands with their
      # placements, the target placements the lifecycle verbs dispatch by,
      # the project's channels — the declared ones, each bound to the
      # publisher the lock contributes under its name (ChannelBinder) and
      # to the placement `deploy` dispatches by — the publishers the lock
      # contributes that the project declares no channel for (the offer
      # `deploy`'s usage names), the publishers themselves, for Ports, and
      # the targets' dependency closure resolved against the lock's groups
      # (Lifecycle::Closure) — what a verb will install and build before a
      # target; nil when the lock could not be read.
      class Bindings < T::Struct
        const :commands, T::Hash[String, ProjectNode]
        const :targets, T::Hash[String, TargetPlacement]
        const :channels, T::Hash[String, BoundChannel]
        const :offered, T::Array[String], default: []
        const :publishers, T::Hash[String, Lifecycle::Publisher]
        const :closure, T.nilable(Lifecycle::Closure)
      end

      # Builds the deployment ledger over a checkout; injected for tests,
      # since the ledger is the forge.
      DeploymentsFactory = T.type_alias { T.proc.params(root: Pathname).returns(Lifecycle::GithubDeployments) }
      # Builds the release archive over a checkout; injected for the same reason.
      ReleasesFactory = T.type_alias { T.proc.params(root: Pathname).returns(Lifecycle::GithubReleases) }

      # The build hosts a run can leave this machine for, made once per run
      # and shared by the command runner and the lifecycle verbs: the
      # project's container (ProjectContainer) and the sync step the
      # Actions-runner transport delivers the tree by (Transport::SyncFor).
      class RemoteHosts < T::Struct
        const :containers, ProjectContainer
        const :sync_for, Transport::SyncFor
      end

      # Builds the remote hosts over a project; injected so tests hand in a
      # container over a fake engine and a sync step that touches no git.
      HostsFactory = T.type_alias { T.proc.params(project: ProjectContext).returns(RemoteHosts) }

      # @param host_os [String] the OS this dev composes its builtins for
      #   ("darwin" / "linux" / "windows"): the platform seams the builtins
      #   default on (`for_host`) and the placement binder read it from
      #   here, so a test through the root pins the host once.
      # @param host_service [Dev::HostService] the machine's side of `up` and
      #   the installs; the real one by default, a fake under test
      sig do
        params(
          ui: Dev::Ui,
          out: T.any(IO, StringIO),
          dev_yaml_path: T.nilable(Pathname),
          manifest_loader: ProjectManifestLoader,
          command_service: T.nilable(CommandService),
          host_rule: HostRule,
          host_os: String,
          host_service: Dev::HostService,
          hosts_factory: HostsFactory,
          deployments_factory: DeploymentsFactory,
          releases_factory: ReleasesFactory,
        ).void
      end
      def initialize(
        ui:,
        out: $stdout,
        dev_yaml_path: Dev.find_dev_yaml_file,
        manifest_loader: ProjectManifestLoader.new,
        command_service: nil,
        host_rule: HostRule.new,
        host_os: Platform.os,
        host_service: Dev::HostService.new,
        hosts_factory: lambda { |project|
          RemoteHosts.new(
            containers: ProjectContainer.new(project_root: project.root, engine_hint: project.engine, ui:),
            sync_for: Transport::DEFAULT_SYNC_FOR,
          )
        },
        deployments_factory: ->(root) { Lifecycle::GithubDeployments.new(gh: Lifecycle::Gh.new(root:)) },
        releases_factory: ->(root) { Lifecycle::GithubReleases.new(gh: Lifecycle::Gh.new(root:)) }
      )
        @ui = ui
        @out = out
        @dev_yaml_path = dev_yaml_path
        @manifest_loader = manifest_loader
        @command_service = command_service
        # One answer to "does this image's work run here?" for the command
        # runner, the container bring-up and `dev up`'s inside check alike.
        @host_rule = host_rule
        @host_os = host_os
        # The machine's side of `up` and the installs (brew tooling, the RC
        # hook, the skills and learnings links), one instance for every
        # builtin that reaches it; injected so a test through the root hands
        # in a fake and converges nothing.
        @host_service = host_service
        @hosts_factory = hosts_factory
        @deployments_factory = deployments_factory
        @releases_factory = releases_factory
      end

      # Runs the dev command specified by the given argv.
      #
      # Composition happens here rather than in the constructor so that
      # everything — the dev.yml parse included, arbitrary project input —
      # stays inside the exit_for error mapping.
      #
      # @param argv [Array[String]] The argv to run the command with.
      # @return [void]
      sig { params(argv: T::Array[String]).void }
      def run(argv)
        manifest = @dev_yaml_path && @manifest_loader.load(@dev_yaml_path)
        context = build_context(manifest)
        service = @command_service || build_command_service(manifest, context)
        service.execute(argv, context:)
      rescue StandardError => e
        exit_for(e)
      end

      private

      # Assemble the per-run ExecutionContext: always the host half; the
      # project half only when a manifest exists. The project's root is the
      # directory of the dev.yml this Runner was given.
      #
      # @param manifest [ProjectManifest, nil]
      # @return [ExecutionContext]
      sig { params(manifest: T.nilable(ProjectManifest)).returns(ExecutionContext) }
      def build_context(manifest)
        return ExecutionContext.new(ui: @ui) if manifest.nil?

        ExecutionContext.new(
          ui: @ui,
          project: ProjectContext.new(
            name: manifest.name,
            root: T.must(@dev_yaml_path).dirname,
            engine: manifest.engine,
            runner_roles: manifest.runner_roles,
            channels: manifest.channels,
            lifecycle_fault: manifest.lifecycle_fault,
          ),
        )
      end

      # The rescue-to-exit mapping of the CLI boundary, in one place. Errors
      # keep their native namespaces all the way up here (no service-layer
      # wrapping); anything unmapped is a dev bug and re-raises with its
      # backtrace.
      #
      # @param error [StandardError]
      # @return [void]
      sig { params(error: StandardError).void }
      def exit_for(error)
        case error
        when CommandRunner::CommandFailedError
          # The child already reported its failure (the shell wrapper prints
          # its ✗ Failed footer); preserve the child's exit code.
          Kernel.exit(error.exit_status)
        when CommandRunner::CommandKilledError
          # A signal killed the child before its footer could run, so report
          # here; exit 128 + signal number (shell convention).
          $stderr.puts "dev: #{error}"
          Kernel.exit(128 + error.signal)
        when CommandRunner::CommandSpawnError
          # The child never started, so nothing was reported; exit 127, the
          # shell's command-not-found convention.
          $stderr.puts "dev: #{error}"
          Kernel.exit(127)
        when CommandRepository::CommandNotFoundError
          # Outside a project the real gap is the missing dev.yml, not the
          # particular name that failed to resolve against the projectless
          # tree.
          if @dev_yaml_path.nil?
            $stderr.puts "dev: no dev.yml found in this directory or any parent."
            $stderr.puts "Run dev from inside a project that defines a dev.yml."
          else
            $stderr.puts "dev: #{error}"
            $stderr.puts "Run 'dev' or 'dev --help' to see available commands."
          end
          Kernel.exit(1)
        when Cli::FlagVocabulary::UsageError
          # Exit 2: the getopt/cobra convention for a malformed command line.
          Cli::UsagePrinter.new.print_usage_error(error, out: $stderr)
          Kernel.exit(2)
        when Lifecycle::ScriptLauncher::LaunchFailedError
          # `dev run` is the process it ran: its status is the verdict a
          # caller (`test: run: dev run X -- <arg>…`) reads.
          $stderr.puts "dev: #{error}"
          Kernel.exit(error.exit_status)
        when ArgumentError, RuntimeError, RunnerRegistry::QueryError, RunnerRegistry::AmendError, RunnerSetup::Error,
             Deps::Installer::InstallFailedError
          # The GitHub ones are its (or gh's) answer at the runner boundary,
          # reported in GitHub's words rather than as a dev bug; the install's
          # failures are the operator's, each cause already worded with its
          # remedy (dev#833). Both manifests' authoring errors arrive as
          # RuntimeErrors: dev.yml's through ProjectManifestLoader's classes,
          # dependencies.rb's through Deps::ManifestError (dev#886).
          $stderr.puts "dev: #{error}"
          Kernel.exit(1)
        else
          raise error
        end
      end

      # The composition root: the one place the repository (consumed only by
      # CommandService, the onion rule) and the builtin tree under its root
      # node are constructed. Which builtins exist is config-gated here —
      # project builtins only with a manifest, the `container` verbs only
      # with a build container.
      #
      # @param manifest [ProjectManifest, nil]
      # @param context [ExecutionContext]
      # @return [CommandService]
      sig { params(manifest: T.nilable(ProjectManifest), context: ExecutionContext).returns(CommandService) }
      def build_command_service(manifest, context)
        return build_projectless_command_service if manifest.nil?

        project_root = context.project!.root
        bindings = bind_placements(manifest, context.project!)
        dependency_service = DependencyService.new(
          manifest_store: Dev::Deps::DependencyManifestStore.new(dir: project_root),
          lockfile_service: build_lockfile_service(context.project!, ui: context.ui, gem_targets: gem_targets(manifest, bindings.closure)),
          install_stamp: Dev::Deps::InstallStamp.new(project_root:),
          lifecycle_fault: manifest.lifecycle_fault,
        )
        # Help and completion walk the tree the service serves, and that tree
        # contains them — a self-reference by construction. The provider
        # captures the `service` local assigned below and dereferences it
        # only at call time, when it exists.
        service = T.let(nil, T.nilable(CommandService))
        # The printer says where each project command runs on this machine,
        # so it reads the same host rule the command runner places by.
        usage_printer = Cli::UsagePrinter.new(epilogue: PROJECT_EPILOGUE, host_rule: @host_rule)
        root_provider = -> { T.must(service).root }
        help = Builtins::HelpCommand.new(usage_printer:, out: @out, root_provider:)
        complete = Builtins::CompleteCommand.new(out: @out, root_provider:)
        # The project's container as a build host, one instance for the
        # command runner and the lifecycle verbs alike, with the sync step
        # that carries the tree to it.
        hosts = @hosts_factory.call(context.project!)
        service = CommandService.new(
          repository: CommandRepository.new(
            root: CommandGroup.root(
              desc: "Development commands for #{manifest.name}",
              children: build_builtins(manifest, context.project!, dependency_service, help:, complete:, bindings:, ui: context.ui, hosts:),
            ),
            project_commands: bindings.commands,
          ),
          executor: build_executor(context, usage_printer, hosts:),
          dependency_service: dependency_service,
        )
        service
      end

      # The project's lock service over what dev's integrations contribute
      # for it (Registry): the lock on disk, the resolver over the
      # integrations' universes with the needs table — each integration's
      # own manifest, read as a library — the lockers, the integrations
      # themselves, and the carried workflows rendered beside the lock from
      # the trees the same store holds.
      #
      # @param project [ProjectContext]
      # @param ui [Ui] what the lock says its work through
      # @param gem_targets [Array<Dev::Deps::GemTarget>] the targets the project ships as gems
      # @return [Dev::Deps::LockfileService]
      sig { params(project: ProjectContext, ui: Ui, gem_targets: T::Array[Dev::Deps::GemTarget]).returns(Dev::Deps::LockfileService) }
      def build_lockfile_service(project, ui:, gem_targets: [])
        registry = Dev::Deps::Registry
        project_root = project.root
        repositories = registry.repositories(project_root:, ui:)
        store = Dev::Deps::LocalStore.new
        integrations = registry.integrations(project_root:, project_name: project.name, store:, ui:)
        Dev::Deps::LockfileService.new(
          store: Dev::Deps::LockfileStore.new(dir: project_root),
          pin_service: Dev::Deps::PinService.new(repositories:, schemes: registry.schemes),
          resolver: Dev::Deps::Resolver.new(
            repositories:,
            schemes: registry.schemes,
            needs: Dev::Deps::IntegrationNeeds.new.table(registry.integration_classes),
          ),
          lockers: registry.lockers(project_root:, gem_targets:),
          integrations:,
          kinds: registry.kinds,
          carried_workflows: Dev::Deps::CarriedWorkflows.new(project_root:, store:, integrations:, ui:),
          ui:,
        )
      end

      # The targets the project ships as gems (`packager: rubygem`, dev#941),
      # each with the groups whose bundler rows are its runtime
      # dependencies: its `deps` closure when the lock is in step with
      # dev.yml, its own `deps` when it is not — the moment `dev deps
      # update` is about to mend, and the gemspec it writes then is what
      # the next load binds over.
      #
      # @param manifest [ProjectManifest]
      # @param closure [Lifecycle::Closure, nil] nil when the lock is out of step
      # @return [Array<Dev::Deps::GemTarget>] in declaration order
      sig { params(manifest: ProjectManifest, closure: T.nilable(Lifecycle::Closure)).returns(T::Array[Dev::Deps::GemTarget]) }
      def gem_targets(manifest, closure)
        manifest.targets.values.filter_map do |declaration|
          groups = declaration.targets.flat_map { |target| closure ? closure.groups(target) : declaration.edges_for(target.platform).deps }.uniq
          Dev::Deps::GemTarget.of(declaration, groups:)
        end
      end

      # Bind every lock-referencing name in dev.yml before the tree is
      # assembled: each project command's `environment:`, each target's per
      # platform, each target's `deps:` and
      # `exports:` against the groups the lock pins with its `depends_on:`
      # against the declared targets (Lifecycle::Closure), each cross
      # edge against the consumer's environment (CrossEdgeCheck), each
      # target's `deps:` against where it is placed (DepsPlacementCheck),
      # each channel's publisher against the publishers the lock
      # contributes, and each channel's protocol placement. An unknown or
      # ambiguous name, a group the lock does not declare or holds only in
      # other environments, an edge admitting several targets or closing a
      # cycle, a cross edge whose dependency the consumer's environment
      # cannot run, a channel with neither `run:` nor a contributed
      # publisher, fails here, at load. The target placements are what
      # `build` and `package` dispatch by, the channel placements what
      # `deploy` does.
      #
      # A lock out of step with the manifest (a pin locked by another dev's
      # template, a group `deps:` names that the lock
      # does not pin yet or pins only in another environment's block, a
      # closure whose pip pins or gems have no
      # interpreter in the lock) is a different failure: its remediation
      # (`dev deps update`) is a project builtin served by this very tree,
      # so it must not make the tree unbuildable — dependencies.rb and
      # dev.yml are edited in one sitting, and the lock catches up after.
      # The commands stay in the tree unbound and no target or channel is
      # placed: the error's message goes to stderr once, help lists the
      # commands, builds and the declared channels without their
      # environments, and a project command, build or deploy asked to run
      # refuses rather than guess.
      #
      # @param manifest [ProjectManifest]
      # @param project [ProjectContext]
      # @return [Bindings]
      # @raise [ProjectImages::UnknownImageError, ProjectImages::AmbiguousEnvironmentImageError]
      # @raise [Lifecycle::Closure::InvalidDependencyError, Lifecycle::Closure::AmbiguousDependencyError,
      #   Lifecycle::Closure::DependencyCycleError, CrossEdgeCheck::InexecutableDependencyError] the manifest's
      #   own faults, which no relock mends
      sig { params(manifest: ProjectManifest, project: ProjectContext).returns(Bindings) }
      def bind_placements(manifest, project)
        binder = PlacementBinder.new(images: project.project_images, host_os: @host_os)
        targets = binder.bind_targets(manifest.targets)
        lockfile = Deps::LockfileStore.new(dir: project.root).read
        closure = Lifecycle::Closure.new(declarations: manifest.targets.values, lock_groups: lockfile.integrations_by_group, kinds: Deps::Registry.kinds)
        CrossEdgeCheck.new(closure:, placements: targets).assert_executable!
        # After the closure: a group the lock does not pin at all is the
        # closure's refusal; this one is for a group it pins elsewhere.
        DepsPlacementCheck.new(group_environments: lockfile.environments_by_group).check!(targets)
        project_publishers = ProjectPublishers.new(root: project.root, ui: @ui, declared: manifest.channels.keys)
        publishers = project_publishers.contributed
        channel_binder = ChannelBinder.new(publishers:, reach: project_publishers.reach)
        channels = channel_binder.bind(manifest.channels)
        faults = channel_binder.faults(manifest.channels)
        placements = binder.bind_channels(channels)
        bound = channels.to_h do |name, channel|
          fault = faults[name]
          [name, BoundChannel.new(channel:, placement: fault ? nil : placements.fetch(name), fault:)]
        end
        Bindings.new(
          commands: binder.bind(manifest.commands), targets:, channels: bound,
          offered: channel_binder.offered(manifest.channels), publishers:, closure:,
        )
      rescue EnvironmentImage::StaleDigestError, DepsPlacementCheck::GroupHeldElsewhereError,
             Lifecycle::Closure::UnknownGroupError, Lifecycle::Closure::MissingInterpreterError => e
        $stderr.puts "dev: #{e.message}"
        unbound = manifest.channels.transform_values { |channel| BoundChannel.new(channel:, placement: nil) }
        Bindings.new(commands: manifest.commands, targets: {}, channels: unbound, publishers: {}, closure: nil)
      end

      # The projectless tree: `up` (its host half is the fresh-box bootstrap
      # — install dev, `dev up`, ready), `runner` (enrollment is a machine
      # concern; `--org` registration and `status` need no project), the
      # global commands (dispatched before the Runner in bin/dev, but listed
      # here so the root usage and `complete` show one whole tree outside a
      # project), and help/completion over that tree. Everything else
      # requires the project, so it simply isn't registered — a lookup miss
      # maps to the no-dev.yml refusal in exit_for.
      #
      # @return [CommandService]
      sig { returns(CommandService) }
      def build_projectless_command_service
        service = T.let(nil, T.nilable(CommandService))
        usage_printer = Cli::UsagePrinter.new(epilogue: PROJECTLESS_EPILOGUE, host_rule: @host_rule)
        root_provider = -> { T.must(service).root }
        builtins = T.let(
          {
            "help" => Builtins::HelpCommand.new(usage_printer:, out: @out, root_provider:),
            "complete" => Builtins::CompleteCommand.new(out: @out, root_provider:),
            "up" => Builtins::UpCommand.new(
              install_deps_command: Builtins::InstallDepsCommand.new(host_service: @host_service), host_service: @host_service, data_root_provisioner:,
            ),
          },
          T::Hash[String, Command],
        )
        builtins.merge!(runner_builtins)
        builtins.merge!(GlobalCatalog.new(out: @out).commands)
        service = CommandService.new(
          repository: CommandRepository.new(
            root: CommandGroup.root(desc: "Commands available outside a project", children: builtins),
            project_commands: {},
          ),
          executor: CommandExecutor.new(
            builtin_executor: BuiltinExecutor.new,
            group_executor: GroupExecutor.new(usage_printer:, out: @out),
          ),
          dependency_service: NoProjectDependencyService.new,
        )
        service
      end

      # Wire the executor composite: one CommandRunner (built from the run's
      # context, the process boundary's collaborators), one BuiltinExecutor,
      # and one ProjectExecutor, shared with the OverriddenExecutor that
      # composes them for the virtual-dispatch arm; the LifecycleExecutor
      # (the verbs' before → seam → after template, no process collaborator
      # of its own); the GroupExecutor shares help's printer and stream
      # (bare `dev` and `dev help` print the same root usage).
      #
      # @param context [ExecutionContext]
      # @param usage_printer [Cli::UsagePrinter]
      # @param hosts [RemoteHosts] the project's container, the one the commands run in
      # @return [CommandExecutor]
      sig { params(context: ExecutionContext, usage_printer: Cli::UsagePrinter, hosts: RemoteHosts).returns(CommandExecutor) }
      def build_executor(context, usage_printer, hosts:)
        project = context.project!
        command_runner = CommandRunner.new(
          ui: context.ui,
          project_root: project.root,
          host_rule: @host_rule,
          containers: hosts.containers,
        )
        builtin_executor = BuiltinExecutor.new
        project_executor = ProjectExecutor.new(command_runner:)
        CommandExecutor.new(
          builtin_executor:,
          group_executor: GroupExecutor.new(usage_printer:, out: @out),
          project_executor:,
          overridden_executor: OverriddenExecutor.new(builtin_executor:, project_executor:),
          lifecycle_executor: LifecycleExecutor.new,
        )
      end

      # @param manifest [ProjectManifest]
      # @param project [ProjectContext] the run's project half (its images decide the container verbs)
      # @param dependency_service [DependencyService]
      # @param help [Builtins::HelpCommand] built by the caller, which owns
      #   the tree self-reference
      # @param complete [Builtins::CompleteCommand] likewise (the completion
      #   plumbing walks the same tree)
      # @param bindings [Bindings] where each target's builds and each
      #   channel's protocol run (both empty when the lock was unreadable)
      # @param ui [Ui] the run's UI, where a remote dispatch prints its crossing
      # @param hosts [RemoteHosts] the project's container and the sync step to it
      # @return [Hash{String => Command}] the root's children
      sig do
        params(
          manifest: ProjectManifest,
          project: ProjectContext,
          dependency_service: DependencyService,
          help: Builtins::HelpCommand,
          complete: Builtins::CompleteCommand,
          bindings: Bindings,
          ui: Ui,
          hosts: RemoteHosts,
        ).returns(T::Hash[String, Command])
      end
      def build_builtins(manifest, project, dependency_service, help:, complete:, bindings:, ui:, hosts:)
        # One install of the lock for `deps install`, `up` and the working
        # verbs, and one reading of what a target demands of it (its
        # closure's groups, the image its build is placed in) for `--target`
        # and the verbs alike.
        lock_installer = LockInstaller.new
        demand = TargetDemand.new(declarations: manifest.targets.values, closure: bindings.closure, placements: bindings.targets)
        install_deps = Builtins::InstallDepsCommand.new(lock_installer:, demand:, host_service: @host_service)
        # One store under the data root for the lifecycle verbs and `cache
        # gc` alike, so they agree on every name; a project declaring no
        # targets has none.
        store = manifest.targets.any? ? Lifecycle::Store.new(project_name: project.name, targets: manifest.targets.values) : nil

        # The project's service dependencies — what `dev up` brings up after
        # the install and `dev down` takes down in reverse — as their ports,
        # in bring-up order. This is the one expression that decides
        # membership: the build containers (an environment service) when the
        # project has an image — the lock pins one
        # (ProjectImages#containerized?). The port objects are the very
        # instances the `container` verbs expose, so `dev up` and
        # `dev container up` are one operation with two entry points.
        services_up = T.let([], T::Array[Builtins::ServiceUp])
        services_down = T.let([], T::Array[Builtins::ServiceDown])
        container_group = T.let(nil, T.nilable(Command))
        if project.project_images.containerized?
          container_up = Builtins::ContainerUpCommand.new(out: @out, ui: @ui, host_rule: @host_rule)
          container_down = Builtins::ContainerDownCommand.new(out: @out, ui: @ui)
          services_up << container_up
          services_down << container_down
          container_group = container_builtins(up: container_up, down: container_down)
        end

        builtins = T.let({
          "help" => help,
          "complete" => complete,
          # `up` composes the same install `dev deps install` runs (the user's
          # intent, extended — it receives the args), then the services.
          "up" => Builtins::UpCommand.new(
            install_deps_command: install_deps, service_dependencies: services_up, host_rule: @host_rule, data_root_provisioner:,
            host_service: @host_service,
          ),
          # Bundler's verbs: update ≈ bundle update, install ≈ bundle install,
          # check ≈ bundle check (inspect and exit non-zero when unsatisfied).
          "deps" => CommandGroup.new(
            path: ["deps"],
            desc: "Manage dependencies",
            category: Command::Category::Environment,
            children: {
              "update" => Builtins::UpdateDepsCommand.new(dependency_service:),
              "install" => install_deps,
              "check" => Builtins::CheckCommand.new(dependency_service:),
              "path" => Builtins::DepsPathCommand.new,
            },
          ),
          # `gc` collects, and `status` reports, the project's artifact
          # store too, when the project has one: the store exists iff
          # `targets:` does.
          "cache" => CommandGroup.new(
            path: ["cache"],
            desc: "Manage host caches",
            category: Command::Category::Workflow,
            children: {
              "gc" => Builtins::CacheGcCommand.new(store:),
              "status" => Builtins::CacheStatusCommand.new(store:, out: @out),
            },
          ),
          # Hidden plumbing for a target's `packager:` script: dev's own
          # archive forms over any directory.
          "pack" => Builtins::PackCommand.new(out: @out),
          # The patch-coverage gate over this checkout: every adopter has
          # it, so it is a builtin, not a dev.yml command (dev#500).
          "coverage" => Builtins::CoverageCommand.new(accessor: coverage_accessor(manifest, project)),
          # The checks over this checkout's CI declarations: every adopter's
          # workflows may ask for its owner's fleet, and the adopter
          # declares nothing for it (dev#1085).
          "ci" => CommandGroup.new(
            path: ["ci"],
            desc: "Check this checkout's CI declarations",
            category: Command::Category::Workflow,
            children: { "lint" => Builtins::CiLintCommand.new },
          ),
        }, T::Hash[String, Command])
        builtins["container"] = container_group if container_group
        # `down` reverses what `up` adds; a project with no service dependency
        # has nothing for it to bring down, so it exists iff the list does.
        unless services_down.empty?
          builtins["down"] = Builtins::DownCommand.new(service_dependencies: services_down, out: @out)
        end
        # The lifecycle verbs are derived from `targets:`: a project that
        # declares none has nothing to build, so they are absent rather than
        # present and refusing. `deploy` likewise from the channels, which
        # need targets to accept builds from. A `targets:` this dev could
        # not read is the one case of present-and-refusing: the verbs the
        # declaration implies stand in, each refusing with the fault when
        # asked, so the rest of the tree — `up` first — serves a dev.yml
        # written for a newer dev (dev#689).
        fault = manifest.lifecycle_fault
        if store
          builtins.merge!(lifecycle_builtins(manifest, project, bindings, store:, demand:, lock_installer:, ui:, hosts:))
        elsif fault
          builtins.merge!(fault.verbs.to_h { |verb| [verb, Builtins::FaultedVerbCommand.new(verb:, fault:)] })
        end
        builtins.merge!(runner_builtins)
        # The global builtins are dispatched before the Runner (bin/dev); they
        # join the project tree so help lists one complete tree.
        builtins.merge!(GlobalCatalog.new(out: @out).commands)
        builtins
      end

      # `dev coverage`'s surface over this checkout: the manifest's report
      # scopes, the gate over the project root (where the reports are) and
      # the patch over the project's git.
      #
      # @param manifest [ProjectManifest]
      # @param project [ProjectContext]
      # @return [Dev::Coverage::Accessor]
      sig { params(manifest: ProjectManifest, project: ProjectContext).returns(Dev::Coverage::Accessor) }
      def coverage_accessor(manifest, project)
        Dev::Coverage::Accessor.new(
          declaration: manifest.coverage,
          gate: Dev::Coverage::Gate.new(root: project.root),
          patches: Dev::Coverage::GitPatch.new(git: Lifecycle::Git.new(root: project.root)),
          out: @out,
        )
      end

      # The container verbs exist only where the lock pins an image: they are
      # this checkout's image and container, so a project without one has
      # nothing for them to act on (the engine's own verbs are global).
      #
      # @param up [Builtins::ContainerUpCommand] the instance `dev up` also holds as a port
      # @param down [Builtins::ContainerDownCommand] likewise for `dev down`
      # @return [Command]
      sig { params(up: Builtins::ContainerUpCommand, down: Builtins::ContainerDownCommand).returns(Command) }
      def container_builtins(up:, down:)
        CommandGroup.new(
          path: ["container"],
          desc: "Manage this checkout's build container",
          category: Command::Category::Environment,
          children: {
            "up" => up,
            "down" => down,
            "reset" => Builtins::ContainerResetCommand.new(out: @out, ui: @ui),
            "status" => Builtins::ContainerStatusCommand.new(out: @out, ui: @ui),
            "exec" => Builtins::ContainerExecCommand.new(out: @out, ui: @ui, host_rule: @host_rule),
          },
        )
      end

      # `build`, `run` and `package` over the project's targets: one
      # selector (argv → build), one dispatcher (build → where it runs,
      # natively or on a remote host), one store under the data root,
      # shared by the verbs so they agree on every name; `run` and
      # `package` make their stage through the one `build`, which installs
      # the target's closure and builds its dependencies first. A check
      # (`test:`/`style:` with `target:`) is `run <target>` under the
      # check's name. The project's `VERSION` file, when any, leads the
      # build id. `deploy`, when the project has channels: the
      # fan-out heading one command per channel, each selecting from the
      # same store or, under `--release`, from the same download of the
      # release's archives, dispatching by the channel's bound placement and
      # recording into one ledger on the forge, which `deploy status` reads
      # back per channel. `release`, when the project declares what one
      # contains: the cut over this checkout's git heading one unit per
      # release build (`release <version> <target>`, which runs the same
      # `package` instance where the build is placed and uploads from
      # there), the release archive and each build's fact on the forge.
      #
      # @param manifest [ProjectManifest]
      # @param project [ProjectContext]
      # @param bindings [Bindings]
      # @param store [Lifecycle::Store] the project's store, shared with `cache gc`
      # @param demand [TargetDemand] what a target asks of the lock, and its edges
      # @param lock_installer [LockInstaller] the install, shared with `deps install`
      # @param ui [Ui]
      # @param hosts [RemoteHosts] the project's container and the sync step to it
      # @return [Hash{String => Command}]
      sig do
        params(
          manifest: ProjectManifest, project: ProjectContext, bindings: Bindings, store: Lifecycle::Store,
          demand: TargetDemand, lock_installer: LockInstaller, ui: Ui, hosts: RemoteHosts,
        ).returns(T::Hash[String, Command])
      end
      def lifecycle_builtins(manifest, project, bindings, store:, demand:, lock_installer:, ui:, hosts:)
        targets = manifest.targets.values
        selector = TargetSelector.new(declarations: targets)
        remotes = RemoteDispatches.new(root: project.root, ui:, out: @out, sync_for: hosts.sync_for, containers: hosts.containers)
        resolver = DispatchResolver.new(host_rule: @host_rule, remotes:)
        dispatcher = TargetDispatcher.new(placements: bindings.targets, resolver:)
        listing = TargetListing.new(targets:, dispatcher:)
        # What each build's archive exports across the release boundary:
        # the lock's pins in the groups its target exports, each at the
        # address its repository reads back from the pin. `release` writes
        # them into the build's fact; `deploy` hands them to the publisher
        # with each store artifact, as `release.json` does for a release's;
        # `run` and a script publisher place the ones a bare destination
        # takes (the peers).
        entries = Deps::LockEntry.new
        lock_store = Deps::LockfileStore.new(dir: project.root, entries:)
        exports = Lifecycle::ExportedPins.new(
          closure: bindings.closure,
          lock_store:,
          repositories: Deps::Registry.repositories(project_root: project.root, ui:),
          kinds: Deps::Registry.kinds,
          entries:,
        )
        # Where a peer goes is the registry's: each integration says where
        # its pins live in a runtime, and which pins are one.
        artifacts = Dev::Deps::LocalStore.new
        peer_placement = Lifecycle::PeerPlacement.new(layouts: Deps::Registry.peer_layouts(project_root: project.root, store: artifacts))
        # A fleet's pool roles are the lock's: read from each roles archive
        # where the install put it, through the archive grammar.
        roles = Dev::Fleet::LockedRoles.new(lock_store:, store: artifacts, reader: RoleArchiveLoader.new)
        ports = Lifecycle::Ports.new(project_root: project.root, publishers: bindings.publishers, peer_placement:, roles:)
        peers = Lifecycle::RuntimePeers.new(
          closure: bindings.closure,
          lock_store:,
          runtimes: Deps::Registry.runtimes(store: artifacts),
          exports:,
          placement: peer_placement,
          executes: Lifecycle::Platform.for_host_os(@host_os),
        )
        # A channel bound with a fault has no publisher to show a tree to;
        # `deploy <channel>` is what refuses it.
        with_protocol = bindings.channels.values.select { |bound| bound.fault.nil? }.map(&:channel)
        build = Builtins::BuildCommand.new(selector:, dispatcher:, listing:, ports:, store:, demand:, lock_installer:, out: @out)
        run = Builtins::RunCommand.new(selector:, dispatcher:, listing:, ports:, store:, build:, peers:, channels: with_protocol, out: @out)
        package = Builtins::PackageCommand.new(selector:, dispatcher:, listing:, ports:, store:, build:, channels: with_protocol, out: @out)
        verbs = T.let({ "build" => build, "run" => run, "package" => package }, T::Hash[String, Command])
        manifest.checks.each { |verb, pattern| verbs[verb] = Builtins::CheckVerbCommand.new(verb:, pattern:, run:) }
        # A fleet repo — one with a `builder: fleet` target — carries the
        # workflow its deploy dispatches; `fleet init` writes it.
        if targets.any? { |declaration| declaration.builder.is_a?(Lifecycle::BuilderSpec::Fleet) }
          verbs["fleet"] = CommandGroup.new(
            path: ["fleet"],
            desc: "The fleet repo's own: write the workflow `dev deploy runners` dispatches on each host",
            category: Command::Category::Lifecycle,
            children: { "init" => Builtins::FleetInitCommand.new },
          )
        end
        # The forge's release archive is built lazily: a project with neither
        # `release:` nor channels never asks for a Gh.
        releases = T.let(nil, T.nilable(Lifecycle::GithubReleases))
        release = manifest.release
        if release
          releases = @releases_factory.call(project.root)
          facts = Lifecycle::ReleaseFacts.new(releases:, targets:, store:)
          unit = Builtins::ReleaseBuildCommand.new(
            release:, selector:, dispatcher:, package:, store:, out: @out,
            upload: Lifecycle::ReleaseUpload.new(releases:, facts:, store:, exports:),
          )
          verbs["release"] = Builtins::ReleaseCommand.new(
            release:,
            cut: Lifecycle::ReleaseCut.new(git: Lifecycle::Git.new(root: project.root)),
            unit:,
            releases:,
            facts:,
            listing:,
            # A publisher whose head is the forge's latest designation
            # moves it on `deploy`, so the cut must not.
            designates_latest: bindings.publishers.values.none?(&:owns_release_designation?),
          )
        end
        return verbs if bindings.channels.empty?

        deployments = @deployments_factory.call(project.root)
        release_archives = Lifecycle::ReleaseArchives.new(releases: releases || @releases_factory.call(project.root), store:, targets:)
        channels = bindings.channels.to_h do |name, bound|
          command = Builtins::DeployCommand.new(
            channel: bound.channel,
            selector: DeploySelector.new(channel: bound.channel, store:, release_archives:, exports:),
            ports:,
            store:,
            resolver:,
            placement: bound.placement,
            fault: bound.fault,
            deployments:,
          )
          [name, command]
        end
        # `status` asks each channel's publisher what it reads back of a
        # deploy; a channel without a placement — faulted, or unbound on an
        # unreadable lock — has none to ask, and the ledger's line stands.
        status_publishers = bindings.channels.values.select(&:placement).to_h { |bound| [bound.channel.name, ports.publisher_for(bound.channel)] }
        verbs["deploy"] = Builtins::DeployAllCommand.new(
          channels:,
          status: Builtins::DeployStatusCommand.new(
            channels: bindings.channels.values.map(&:channel), deployments:, publishers: status_publishers, out: @out,
          ),
          offered: bindings.offered,
        )
        verbs
      end

      # The step that makes this host's shared data root exist, or nil
      # where it does not apply (not Linux, an overridden root).
      #
      # @return [Dev::LinuxDataRootProvisioner, nil]
      sig { returns(T.nilable(Dev::LinuxDataRootProvisioner)) }
      def data_root_provisioner
        Dev::LinuxDataRootProvisioner.for_host(host_os: @host_os)
      end

      # The Windows side a WSL runner needs, or nil off WSL.
      #
      # @return [Dev::WslRunnerHost, nil]
      sig { returns(T.nilable(Dev::WslRunnerHost)) }
      def wsl_runner_host
        Dev::WslRunnerHost.for_host(host: Dev::WslHost.new(host_os: @host_os))
      end

      # The host rule for a runner's identity: on Linux the runner user as
      # this host resolves it, elsewhere nil.
      #
      # @return [Dev::RunnerHost::RunnerUserFactory]
      sig { returns(Dev::RunnerHost::RunnerUserFactory) }
      def runner_user_factory
        ->(ui) { Dev::RunnerUser.for_host(ui: ui, host_os: @host_os) }
      end

      # The host convergence `dev runner up` runs and `dev runner register`
      # runs first, with this host's OS deciding each side (the data root,
      # the WSL side, the host rule); built per call over the call's Ui.
      #
      # @return [Builtins::RunnerUpCommand::RunnerHostFactory]
      sig { returns(Builtins::RunnerUpCommand::RunnerHostFactory) }
      def runner_host_factory
        ->(ui) { Dev::RunnerHost.new(ui:, runner_user_factory:, data_root_provisioner:, wsl_runner_host:) }
      end

      # `runner` is ungated: enrollment is a machine concern (register derives
      # the repo label from the enclosing project; a role by address and a
      # grant need no project at all), so the command exists everywhere —
      # including the projectless catalog. `plan` and `apply` read a
      # fleet's plan against this host and drive the three verbs with the
      # same host seams; `join` enrolls the fleet's management slot those
      # two observe (dev#1208).
      #
      # @return [Hash{String => Command}]
      sig { returns(T::Hash[String, Command]) }
      def runner_builtins
        fleet_host_reader = FleetHostReader.new(runner_user_factory:)
        {
          "runner" => CommandGroup.new(
            path: ["runner"],
            desc: "Converge, enroll, inspect or unenroll this host as a self-hosted runner; grant a repo a role's pool; plan and apply a fleet's plan here",
            category: Command::Category::Environment,
            children: {
              "up" => Builtins::RunnerUpCommand.new(runner_host_factory:, runner_user_factory:),
              "register" => Builtins::RunnerRegisterCommand.new(runner_host_factory:, runner_user_factory:),
              "grant" => Builtins::RunnerGrantCommand.new(runner_user_factory:),
              "join" => Builtins::RunnerJoinCommand.new(runner_user_factory:),
              "status" => Builtins::RunnerStatusCommand.new(runner_user_factory:),
              "unregister" => Builtins::RunnerUnregisterCommand.new(runner_user_factory:),
              "plan" => Builtins::RunnerPlanCommand.new(reader: fleet_host_reader),
              "apply" => Builtins::RunnerApplyCommand.new(
                reader: fleet_host_reader,
                applier_factory: Builtins::RunnerApplyCommand.applier_factory(
                  register_factory: Builtins::RunnerApplyCommand.register_factory(runner_host_factory:, runner_user_factory:),
                  unregister: Builtins::RunnerUnregisterCommand.new(runner_user_factory:),
                ),
              ),
            },
          ),
        }
      end
    end
  end
end
