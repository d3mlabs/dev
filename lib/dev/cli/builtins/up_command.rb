# typed: strict
# frozen_string_literal: true

require "dev/cli/command"
require "dev/credentials"
require "dev/cli/builtins/install_deps_command"
require "dev/cli/builtins/service_up"
require "dev/cold_root"
require "dev/container_context"
require "dev/cli/host_rule"
require "dev/host_service"
require "dev/linux_data_root_provisioner"

module Dev
  module Cli
    module Builtins
      # `dev up` is a virtual slot: this builtin installs locked deps, and a
      # project `up:` command in dev.yml overrides it into an OverriddenCommand
      # — the builtin install runs first (super()), then the project's
      # provisioning. Projects with only a dependencies.rb get `dev up` for
      # free. `up` also ensures the `dev cd` shell hook (idempotent) —
      # provisioning is where dev's RC hooks land, next to the shadowenv one.
      #
      # `up` is a hybrid command: its host half (converge + RC hook) always
      # runs, and its project half requires the project context. Outside any
      # project the host half IS the fresh-box bootstrap — install dev,
      # `dev up`, ready — so a nil project is a supported state, not an error.
      #
      # `dev up --no-cache` is the project half as a cold run: a throwaway
      # data root, a one-shot container, nothing reused and nothing kept.
      class UpCommand < BuiltinCommand
        extend T::Sig

        # `dev up --no-cache`: the cold run topology (see call_cold).
        NO_CACHE_FLAG = "--no-cache"

        # @param install_deps_command [InstallDepsCommand] the `dev deps install`
        #   body — a CLI intent `dev up` extends, so it receives the user's args
        # @param host_service [Dev::HostService] the host layer
        # @param service_dependencies [Array<ServiceUp>] the services this
        #   project depends on — things that must be *running* for it to build
        #   and run — through the one port `dev up` needs from each: bring-up,
        #   given the project. They are operations, not CLI intents: `dev up`
        #   orchestrates them and never hands them the user's args (contrast
        #   install_deps_command). Composed in bring-up order at the root from
        #   dev.yml: the build container (an environment service, the lock's
        #   `image` pins) today; application services later. What this
        #   project provides to others is never in this list.
        # @param inside_container [Boolean] whether this dev runs inside a
        #   dev-managed container (ContainerContext). Inside, `up` is the deps
        #   install alone: the host layer, credentials and service bring-up
        #   belong to the host dev that started the container.
        # @param host_rule [Dev::Cli::HostRule] inside, whether this container is
        #   still the lock's image (HostRule#assert_container_current!)
        # @param data_root_provisioner [Dev::LinuxDataRootProvisioner, nil]
        #   the step that makes a Linux host's `/var/lib/dev` exist; nil
        #   where it does not apply (a Mac, an overridden root)
        sig do
          params(
            install_deps_command: InstallDepsCommand,
            host_service: Dev::HostService,
            service_dependencies: T::Array[ServiceUp],
            inside_container: T::Boolean,
            host_rule: Dev::Cli::HostRule,
            data_root_provisioner: T.nilable(Dev::LinuxDataRootProvisioner),
          ).void
        end
        def initialize(install_deps_command:, host_service: Dev::HostService.new, service_dependencies: [],
                       inside_container: Dev::ContainerContext.inside?, host_rule: Dev::Cli::HostRule.new,
                       data_root_provisioner: Dev::LinuxDataRootProvisioner.for_host)
          super()
          @install_deps_command = install_deps_command
          @host_service = host_service
          @service_dependencies = service_dependencies
          @inside_container = inside_container
          @host_rule = host_rule
          @data_root_provisioner = data_root_provisioner
        end

        sig { override.returns(String) }
        def desc
          "Install locked deps and bring the build container up, then run the project's up command if it defines one"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        # Its own cold-run switch, plus everything the composed install takes
        # (the args are handed on to it).
        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(NO_CACHE_FLAG, desc: "provision the project from an empty data root, proving the cold path; the warm state is untouched"),
            *@install_deps_command.flags,
          ]
        end

        # up IS the staleness remediation — never nag before it.
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        # `dev up` treats a stale stamp as its expected precondition and
        # rewrites it after a fully-successful run.
        sig { override.returns(T::Boolean) }
        def stamps?
          true
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          no_cache = args.flag?(NO_CACHE_FLAG)
          return call_inside(args:, context:, no_cache:) if @inside_container
          return call_cold(args:, context:) if no_cache

          # The host layer converges before project provisioning (self-update
          # + org Brewfile): project installs may lean on host tools (gh,
          # brew). Warn-only — never blocks the project. Shipped skills link
          # here too: `up` is the fresh-box bootstrap, so the machine's skill
          # links must exist after it, not after the first `dev plan`.
          tooling = @host_service.converge_tooling
          @host_service.install_rc_hook
          @host_service.sync_skills(project_root: nil)
          # The data root is the machine's, so it is the host half's: it must
          # exist at its final path before anything installs into it.
          @data_root_provisioner&.provision!(ui: context.ui)
          project = context.project
          if project.nil?
            # In-project runs sync learnings via the composed dev deps install
            # (project-linked); the projectless bootstrap syncs the machine
            # artifacts here or a fresh box would have none.
            @host_service.sync_learnings(project_root: nil)
            context.ui.note(host_layer_summary(tooling))
            context.ui.note("dev: no dev.yml here — run dev up inside a project to provision it too.")
            return
          end

          @install_deps_command.call(args:, context:)
          # After the install: a service's bring-up may need locked deps on
          # disk (the build container's image build mounts version-resolved
          # volumes). After `dev up` the first command that needs a service
          # finds it running instead of paying for it lazily. The service
          # sees the same ask the install did: a narrowing that leaves its
          # pin out leaves it down, one that keeps it is what it installs.
          selection = @install_deps_command.selection_of(args)
          @service_dependencies.each { |service| service.up(project:, selection:) }
        end

        private

        # The projectless bootstrap's one-line sum of the host layer. It has
        # to be true: when the brew tooling (dev's self-update, the org
        # Brewfile) was skipped because the prefix is another user's, the
        # operator who ran `dev up` to upgrade dev reads that here, with
        # whose it is and the by-hand converge — jobs converge it otherwise.
        # In a checkout the skip stays silent (HostService#converge_tooling).
        #
        # @param tooling [Dev::HostService::ToolingOutcome] what the brew layer's converge did
        # @return [String]
        sig { params(tooling: Dev::HostService::ToolingOutcome).returns(String) }
        def host_layer_summary(tooling)
          return "dev: host layer converged." unless tooling.skipped

          owner = tooling.prefix_owner
          whose, by_hand = if owner
            ["#{owner}'s", "sudo -iu #{owner} dev up"]
          else
            ["another user's", "dev up as the brew prefix's owner"]
          end
          "dev: host layer converged — brew tooling is #{whose} and was skipped (jobs converge it; by hand: #{by_hand})"
        end

        # The cold shape of `up` (`--no-cache`): the project half alone, run
        # from nothing — a throwaway data root stands in for the warm one for
        # the duration (ColdRoot), the install lands there, and each service
        # does its cold bring-up (a one-shot container for the build
        # container) over it. The warm store and the persistent container are
        # not touched; the host layer is not converged — a cold run proves the
        # project provisions, and `dev up` is what converges the host.
        #
        # @param args [Cli::ParsedArgs] the user's args
        # @param context [ExecutionContext]
        # @return [void]
        sig { params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call_cold(args:, context:)
          project = context.project
          if project.nil?
            context.ui.note("dev: dev up --no-cache needs a project — it provisions one from nothing.")
            return
          end

          Dev::ColdRoot.with do |root|
            context.ui.note("dev: cold run — data root #{root} (removed afterwards)")
            @install_deps_command.call(args:, context:)
            selection = @install_deps_command.selection_of(args)
            @service_dependencies.each { |service| service.cold_up(project:, selection:) }
          end
        end

        # The inside shape of `up`: the deps install and nothing else. There is
        # no host layer to converge (the container's dev is provisioned by the
        # host's and cannot self-update), no credentials to prompt for (the host
        # resolves and injects them), and no service to bring up (we are in it).
        #
        # @param args [Cli::ParsedArgs] the user's args, handed to the install body
        # @param context [ExecutionContext]
        # @param no_cache [Boolean] whether `--no-cache` was asked for — a
        #   host-side topology (throwaway root, one-shot container) that has no
        #   meaning here; reported, then the plain install runs
        # @return [void]
        # @raise [Dev::Cli::HostRule::ContainerDriftError] this container is not the lock's image
        sig { params(args: Cli::ParsedArgs, context: ExecutionContext, no_cache: T::Boolean).void }
        def call_inside(args:, context:, no_cache:)
          if context.project.nil?
            context.ui.note("dev: inside a container with no dev.yml — nothing to provision.")
            return
          end

          context.ui.note("dev: #{NO_CACHE_FLAG} runs from the host (a throwaway data root and a one-shot container) — ignored inside.") if no_cache
          # A container made from an older recipe cannot replace itself: say
          # so here, before anything installs into it, rather than at the
          # first command.
          @host_rule.assert_container_current!(context.project!.project_images.pinned)
          @install_deps_command.call(args:, context:)
        end
      end
    end
  end
end
