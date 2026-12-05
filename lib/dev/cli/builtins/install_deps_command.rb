# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/cli/command"
require "dev/cli/lock_installer"
require "dev/cli/target_demand"
require "dev/container_context"
require "dev/deps/selection"
require "dev/host_service"

module Dev
  module Cli
    module Builtins
      # `dev deps install [--group <g>]... [--except <g>]... [--integration <i>]... [--target <t>]... [--pinned-taps]`:
      # install what the lockfile pins for this machine (Cli::LockInstaller),
      # optionally narrowed to dependency groups, integrations and what
      # named targets demand — shared with the `up` builtin, which composes
      # this command. The only inside/outside difference is that the
      # host-side hygiene hooks (skill links, learnings) stay off inside the
      # build container.
      # `--group build --integration brew` narrows an install to the toolchain
      # the lock pins; `--target snappy-tests` to the groups the target's
      # dependency closure names and the image its build is placed in
      # (Cli::TargetDemand); `--pinned-taps` is the reproducible mode: brew
      # installs from taps checked out at the commits the lock names instead
      # of from brew's moving API (BrewIntegration).
      class InstallDepsCommand < BuiltinCommand
        extend T::Sig

        # The repeatable narrowing flags (`--group build --group=test`) —
        # the words of a Deps::Selection, which is what they parse to.
        GROUP_FLAG = Dev::Deps::Selection::GROUP_FLAG
        EXCEPT_FLAG = Dev::Deps::Selection::EXCEPT_FLAG
        INTEGRATION_FLAG = Dev::Deps::Selection::INTEGRATION_FLAG
        TARGET_FLAG = Dev::Deps::Selection::TARGET_FLAG
        PINNED_TAPS_FLAG = Dev::Deps::Selection::PINNED_TAPS_FLAG

        # @param lock_installer [Cli::LockInstaller] the install itself
        # @param demand [Cli::TargetDemand] what a `--target` word resolves
        #   to; the empty one outside a project with targets
        # @param host_service [Dev::HostService] the host hygiene hooks
        # @param inside_container [Boolean] whether this dev runs inside a
        #   dev-managed container (ContainerContext): the host-side hygiene
        #   hooks stay off there
        sig do
          params(
            lock_installer: Cli::LockInstaller,
            demand: Cli::TargetDemand,
            host_service: Dev::HostService,
            inside_container: T::Boolean,
          ).void
        end
        def initialize(
          lock_installer: Cli::LockInstaller.new,
          demand: Cli::TargetDemand::NONE,
          host_service: Dev::HostService.new,
          inside_container: Dev::ContainerContext.inside?
        )
          super()
          @lock_installer = lock_installer
          @demand = demand
          @host_service = host_service
          @inside_container = inside_container
        end

        sig { override.returns(String) }
        def desc
          "Install locked dependencies on this machine"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(GROUP_FLAG, takes_value: true, desc: "install only this dependency group (repeatable)"),
            Cli::Flag.new(EXCEPT_FLAG, takes_value: true, desc: "skip this dependency group (repeatable)"),
            Cli::Flag.new(INTEGRATION_FLAG, takes_value: true, desc: "install only this integration's pins, e.g. brew (repeatable)"),
            Cli::Flag.new(TARGET_FLAG, takes_value: true, desc: "install only what this target's dependency closure demands (repeatable)"),
            Cli::Flag.new(PINNED_TAPS_FLAG, desc: "brew installs from taps checked out at the commits the lock names, not its moving API"),
          ]
        end

        # dev deps install IS the remediation for a stale install — never nag
        # before it.
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        # A fully-successful install records the installed stamp (the CI-side
        # install path of the staleness check).
        sig { override.returns(T::Boolean) }
        def stamps?
          true
        end

        # Install what the lock pins inside the operator's ask, then the
        # host hygiene hooks.
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          project = context.project!
          @lock_installer.install(project:, selection: selection_of(args), ui: context.ui)
          return if @inside_container

          # Installing a dependency includes its shipped skills: finish by
          # materializing the skill channels (the locked gem set's land
          # project-scoped), and refresh the machine's org learnings artifacts
          # (both hooks are best-effort and never raise).
          # This is hygiene, not a bootstrap contract: workflows that must start
          # on fresh invariants (e.g. ai-flow's runner) run an explicit blocking
          # `dev learnings sync` step instead of relying on this side effect.
          # Host-side only: the links land in the mounted project tree and must
          # name the host's gem paths, and the learnings are the host's.
          @host_service.sync_skills(project_root: project.root)
          @host_service.sync_learnings(project_root: project.root)
        end

        # The operator's ask, read off the command line once — the one place
        # the flags become a Selection; `dev up` reads it here too, for the
        # same args it hands this install. A `--target` word is resolved to
        # its demand here, where the project's graph is in hand.
        #
        # @param args [Cli::ParsedArgs] the command's parsed argv
        # @return [Dev::Deps::Selection]
        # @raise [Cli::TargetDemand::NoTargetsError, Cli::TargetDemand::UnresolvedGraphError]
        # @raise [Lifecycle::TargetPattern::UnknownTargetError] and the grammar's other refusals
        sig { params(args: Cli::ParsedArgs).returns(Dev::Deps::Selection) }
        def selection_of(args)
          targets = args.values(TARGET_FLAG)
          Dev::Deps::Selection.new(
            groups: symbol_flags(args, GROUP_FLAG),
            except: symbol_flags(args, EXCEPT_FLAG) || [],
            integration_types: symbol_flags(args, INTEGRATION_FLAG),
            targets:,
            demand: @demand.demand_for(targets),
            pinned_taps: args.flag?(PINNED_TAPS_FLAG),
          )
        end

        private

        # The symbols named by a repeatable flag, as given, or nil when the
        # flag never appears (nil is the Selection's "no narrowing on this
        # axis").
        #
        # @param args [Cli::ParsedArgs] the command's parsed argv
        # @param flag [String] GROUP_FLAG, EXCEPT_FLAG or INTEGRATION_FLAG
        # @return [Array<Symbol>, nil]
        sig { params(args: Cli::ParsedArgs, flag: String).returns(T.nilable(T::Array[Symbol])) }
        def symbol_flags(args, flag)
          names = args.values(flag)
          return nil if names.empty?

          names.map(&:to_sym)
        end
      end
    end
  end
end
