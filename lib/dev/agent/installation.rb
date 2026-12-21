# typed: strict
# frozen_string_literal: true

require_relative "../provisioning_guard"
require_relative "../runner_user"
require_relative "../ui"
require_relative "provider"

module Dev
  module Agent
    # Whether a provider's command is on a PATH, and the one place that
    # puts it there: the catalogue's `install:` line, run by the agent
    # role's host converge (RunnerHost, for a host with a confined
    # identity) alone. The CLI is host state, so it is the prefix owner's
    # to install: on a Linux build host the runner user's, through its
    # sudo edge (RunnerUser#sudo_argv) at the operator's terminal; on a
    # Mac the operator's own. A laptop's `dev up` installs no agent CLI —
    # the verbs that need one refuse with the same line
    # (Session::ProviderMissingError) — and no agent CLI is a dependency
    # of dev's or a row of the org Brewfile.
    class Installation
      extend T::Sig

      # The install line exited nonzero.
      class InstallFailedError < RuntimeError; end

      # Runs the install line. `run` streams — an install is something the
      # operator watches, and sudo may ask — and is a provisioning seam,
      # so the test kill-switch gates it (ProvisioningGuard).
      class Executor
        extend T::Sig

        # The boundary a test should have replaced when the guard fires.
        STUB_HINT = "Dev::Agent::Installation.new(executor: …) with a recording executor"

        # @param cmd [Array<String>] argv, never a shell string
        # @return [Boolean]
        # @raise [ProvisioningGuard::ForbiddenError] while the test harness arms the guard
        sig { params(cmd: String).returns(T::Boolean) }
        def run(*cmd)
          ProvisioningGuard.check!("run #{cmd.join(" ")}", stub_hint: STUB_HINT)
          !!T.unsafe(Kernel).system(*cmd)
        end
      end

      # @param path [String] the PATH the executable is looked for on — the
      #   process's own for a verb about to spawn, the runner user's for the
      #   host converge (what the jobs see)
      # @param executor [#run] the install line's runner
      sig { params(path: String, executor: T.untyped).void }
      def initialize(path: ENV.fetch("PATH", ""), executor: Executor.new)
        @path = path
        @executor = executor
      end

      # Whether the provider's executable is on the PATH.
      #
      # @param provider [Provider]
      # @return [Boolean]
      sig { params(provider: Provider).returns(T::Boolean) }
      def present?(provider)
        name = provider.executable
        return File.executable?(name) if name.include?(File::SEPARATOR)

        @path.split(File::PATH_SEPARATOR).any? do |dir|
          candidate = File.join(dir, name)
          File.file?(candidate) && File.executable?(candidate)
        end
      end

      # Install the provider's command when it is missing: the catalogue's
      # line, run through the shell as written (one line of the operator's
      # own vocabulary — `brew install …`, `npm install -g …`), as the
      # runner user where there is one (the prefix is its), under a step
      # the operator watches. Present already is a note.
      #
      # @param provider [Provider]
      # @param ui [Dev::Ui]
      # @param runner_user [Dev::RunnerUser, nil] the prefix owner on a Linux host; nil on a Mac
      # @return [void]
      # @raise [InstallFailedError]
      sig { params(provider: Provider, ui: Ui, runner_user: T.nilable(RunnerUser)).void }
      def converge!(provider, ui:, runner_user: nil)
        if present?(provider)
          ui.note("{{v}} agent provider #{provider.name}: `#{provider.executable}` is installed")
          return
        end

        install = ["sh", "-c", provider.install]
        argv = runner_user ? runner_user.sudo_argv(*install) : install
        who = runner_user ? " as #{runner_user.name}" : ""
        ui.step("Installing the #{provider.name} agent CLI#{who} (#{provider.install})") do
          unless @executor.run(*argv)
            raise InstallFailedError, "installing the #{provider.name} agent CLI failed: `#{provider.install}` exited nonzero"
          end
        end
      end
    end
  end
end
