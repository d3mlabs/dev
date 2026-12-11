# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dev/deps"
require "dev/deps/activation_check"
require "dev/deps/dependency_target_selection"
require "dev/deps/environment"
require "dev/deps/installer"
require "dev/deps/integration"
require "dev/deps/local_store"
require "dev/deps/lockfile"
require "dev/deps/lockfile_store"
require "dev/deps/registry"
require "dev/deps/selection"
require "dev/deps/shadowenv_exec"
require "dev/host_environment"
require "dev/project_shadowenv"
require "dev/lifecycle/platform"
require "dev/shadowenv_trust"
require "dev/ui"
require_relative "execution_context"

module Dev
  module Cli
    # The install of a project's lock on this machine, as one step every
    # entry point shares: `dev deps install` and `dev up` run it as the
    # operator's ask, the working verbs (`build`, `run`, `package`) run it
    # narrowed to what their target demands before acting. Every build host
    # runs the same install against its own data root, the project's
    # interpreters included: the locked Ruby and Python are brew pins that
    # install and activate in brew's batch ahead of bundler and pip, on a
    # workstation and inside the build container alike.
    #
    # Only the install is here. What rides beside it on `dev deps install`
    # — the host hygiene hooks, the installed stamp — is that command's, so
    # a verb installing its closure gets the pins and nothing else.
    class LockInstaller
      extend T::Sig

      # Builds the Installer for a lockfile + integrations pair over the Ui
      # the run speaks through and the activation check it proves its
      # interpreters with; injected so tests can substitute a fake without
      # touching the host.
      InstallerFactory = T.type_alias do
        T.proc.params(
          lockfile: Dev::Deps::Lockfile,
          integrations: T::Hash[Symbol, Dev::Deps::Integration],
          ui: Dev::Ui,
          activation_check: Dev::Deps::ActivationCheck,
        ).returns(Dev::Deps::Installer)
      end

      # Builds the activation check for a project root: the probe runs
      # under that root's shadowenv and reads its `.shadowenv.d`.
      ActivationCheckFactory = T.type_alias { T.proc.params(project_root: Pathname).returns(Dev::Deps::ActivationCheck) }

      # @param installer_factory [InstallerFactory]
      # @param shadowenv_trust [Dev::ShadowenvTrust] trusts the project's
      #   shadowenv for the running user before the integrations spawn under it
      # @param host_environment [Dev::HostEnvironment] what this machine was
      #   provisioned from — the image whose environment this install is,
      #   when there is one
      # @param activation_check [ActivationCheckFactory] the check that the
      #   activated PATH resolves each installed interpreter pin to its
      #   version, which the installer runs as it goes
      sig do
        params(
          installer_factory: InstallerFactory,
          shadowenv_trust: Dev::ShadowenvTrust,
          host_environment: Dev::HostEnvironment,
          activation_check: ActivationCheckFactory,
        ).void
      end
      def initialize(
        installer_factory: lambda { |lockfile, integrations, ui, activation_check|
          Dev::Deps::Installer.new(lockfile:, integrations:, ui:, activation_check:)
        },
        shadowenv_trust: Dev::ShadowenvTrust.new,
        host_environment: Dev::HostEnvironment.new,
        activation_check: lambda { |project_root|
          Dev::Deps::ActivationCheck.new(
            exec: Dev::Deps::ShadowenvExec.new(project_root:),
            shadowenv_dir: Dev::ProjectShadowenv.new(project_root).dir,
          )
        }
      )
        @installer_factory = installer_factory
        @shadowenv_trust = shadowenv_trust
        @host_environment = host_environment
        @activation_check = activation_check
      end

      # Install what the project's lock pins for this machine, inside the
      # selection: filtered to the detected env, to the pins the environment
      # this install runs in holds (#environment) so e.g. a Mac never
      # downloads the Linux engine, then to what the ask names;
      # and within a pin locking several targets, to the ones this machine
      # executes and the ask's targets build for.
      #
      # The interpreter pins the install covers are probed through the
      # activation it writes, under this project's shadowenv
      # (Dev::Deps::ActivationCheck, run by the installer as each batch
      # lands and once more at the end): an install whose PATH runs another
      # Ruby than the pin's is not a success, whatever put it there.
      #
      # @param project [ProjectContext] the project whose lock installs
      # @param selection [Dev::Deps::Selection] the subset of the lock asked for
      # @param ui [Dev::Ui] what the install says its work through
      # @return [void]
      # @raise [Dev::Deps::Installer::InstallFailedError] an integration
      #   reported failures, or a batch's interpreter resolved wrong
      # @raise [Dev::Deps::ActivationCheck::InterpreterMismatchError] the
      #   activated PATH resolves an installed interpreter pin to another version
      sig { params(project: ProjectContext, selection: Dev::Deps::Selection, ui: Dev::Ui).void }
      def install(project:, selection:, ui:)
        lockfile = Dev::Deps::LockfileStore.new(dir: project.root).read
        host = Dev::Deps.detect_host

        # The integrations spawn under this side's shadowenv (bundler, pip
        # — ShadowenvExec), which refuses a directory this user has not
        # trusted and, given none at all, searches upward — into the host's
        # from inside the container. Trust is the user's, not the files': a
        # fresh container's builder over an already-written .shadowenv.d
        # has none, and the writers only trust after a write; so the
        # directory is made and trusted first (Dev::ShadowenvTrust).
        @shadowenv_trust.ensure!(project_root: project.root)
        integrations = integrations(
          project, ui:, pin_taps: selection.pinned_taps, target_selection: target_selection(host:, selection:),
        )
        installer = @installer_factory.call(lockfile, integrations, ui, @activation_check.call(project.root))
        # The environment this install runs in: the image this machine was
        # provisioned from (its marker), else the host of this OS.
        environment = Dev::Deps::Environment.current(image: @host_environment.name, host_os: host)
        installer.install(env: Dev::Deps.detect_env, environment:, selection:)
      end

      private

      # Which of a pin's locked targets this install fetches: the ones for
      # the platform this side executes — the host's own OS, which inside
      # a container is the image's, the answer `EnvironmentImage#executes?`
      # gives for the same platform — and the ones the ask's targets build
      # for.
      #
      # @param host [String] the detected host OS ("darwin" / "linux")
      # @param selection [Dev::Deps::Selection] the ask, carrying its targets' demand
      # @return [Dev::Deps::DependencyTargetSelection]
      sig { params(host: String, selection: Dev::Deps::Selection).returns(Dev::Deps::DependencyTargetSelection) }
      def target_selection(host:, selection:)
        Dev::Deps::DependencyTargetSelection.for(executes: Lifecycle::Platform.for_host_os(host), demand: selection.demand)
      end

      # The integrations that install on this build host — the same set on
      # a workstation, a box and inside a build container, each against its
      # own data root.
      #
      # @param project [ProjectContext]
      # @param ui [Dev::Ui] what the integrations say their installs through
      # @param pin_taps [Boolean] brew installs from taps pinned at the lock's commits
      # @param target_selection [Dev::Deps::DependencyTargetSelection] which
      #   of a pin's locked targets this install fetches
      # @return [Hash{Symbol => Dev::Deps::Integration}]
      sig do
        params(
          project: ProjectContext, ui: Dev::Ui, pin_taps: T::Boolean, target_selection: Dev::Deps::DependencyTargetSelection,
        ).returns(T::Hash[Symbol, Dev::Deps::Integration])
      end
      def integrations(project, ui:, pin_taps:, target_selection:)
        Dev::Deps::Registry.host_integrations(
          project_root: project.root, project_name: project.name, store: Dev::Deps::LocalStore.new, ui:, pin_taps:, target_selection:,
        )
      end
    end
  end
end
