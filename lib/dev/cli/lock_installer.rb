# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dev/deps"
require "dev/deps/installer"
require "dev/deps/integration"
require "dev/deps/local_store"
require "dev/deps/lockfile"
require "dev/deps/lockfile_store"
require "dev/deps/registry"
require "dev/deps/selection"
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
      # the run speaks through; injected so tests can substitute a fake
      # without touching the host.
      InstallerFactory = T.type_alias do
        T.proc.params(
          lockfile: Dev::Deps::Lockfile,
          integrations: T::Hash[Symbol, Dev::Deps::Integration],
          ui: Dev::Ui,
        ).returns(Dev::Deps::Installer)
      end

      # @param installer_factory [InstallerFactory]
      # @param shadowenv_trust [Dev::ShadowenvTrust] trusts the project's
      #   shadowenv for the running user before the integrations spawn under it
      sig { params(installer_factory: InstallerFactory, shadowenv_trust: Dev::ShadowenvTrust).void }
      def initialize(
        installer_factory: ->(lockfile, integrations, ui) { Dev::Deps::Installer.new(lockfile:, integrations:, ui:) },
        shadowenv_trust: Dev::ShadowenvTrust.new
      )
        @installer_factory = installer_factory
        @shadowenv_trust = shadowenv_trust
      end

      # Install what the project's lock pins for this machine, inside the
      # selection: filtered to the detected env and host OS so e.g. a Mac
      # never downloads the Linux engine, then to what the ask names.
      #
      # @param project [ProjectContext] the project whose lock installs
      # @param selection [Dev::Deps::Selection] the subset of the lock asked for
      # @param ui [Dev::Ui] what the install says its work through
      # @return [void]
      sig { params(project: ProjectContext, selection: Dev::Deps::Selection, ui: Dev::Ui).void }
      def install(project:, selection:, ui:)
        lockfile = Dev::Deps::LockfileStore.new(dir: project.root).read

        # The integrations spawn under this side's shadowenv (bundler, pip
        # — ShadowenvExec), which refuses a directory this user has not
        # trusted and, given none at all, searches upward — into the host's
        # from inside the container. Trust is the user's, not the files': a
        # fresh container's builder over an already-written .shadowenv.d
        # has none, and the writers only trust after a write; so the
        # directory is made and trusted first (Dev::ShadowenvTrust).
        @shadowenv_trust.ensure!(project_root: project.root)
        installer = @installer_factory.call(lockfile, integrations(project, ui:, pin_taps: selection.pinned_taps), ui)
        installer.install(env: Dev::Deps.detect_env, host: Dev::Deps.detect_host, selection:)
      end

      private

      # The integrations that install on this build host — the same set on
      # a workstation, a box and inside a build container, each against its
      # own data root.
      #
      # @param project [ProjectContext]
      # @param ui [Dev::Ui] what the integrations say their installs through
      # @param pin_taps [Boolean] brew installs from taps pinned at the lock's commits
      # @return [Hash{Symbol => Dev::Deps::Integration}]
      sig { params(project: ProjectContext, ui: Dev::Ui, pin_taps: T::Boolean).returns(T::Hash[Symbol, Dev::Deps::Integration]) }
      def integrations(project, ui:, pin_taps:)
        Dev::Deps::Registry.host_integrations(
          project_root: project.root, project_name: project.name, store: Dev::Deps::LocalStore.new, ui:, pin_taps:,
        )
      end
    end
  end
end
