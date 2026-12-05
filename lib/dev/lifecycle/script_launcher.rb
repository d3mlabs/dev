# typed: strict
# frozen_string_literal: true

require "pathname"
require "shellwords"
require "dev/project_shadowenv"
require_relative "target"
require_relative "launcher"
require_relative "script_env"
require_relative "shell"

module Dev
  module Lifecycle
    # The script form of the Launcher port: the target's `run:` command,
    # run at the project root with the build in its env (`DEV_TARGET`,
    # `DEV_PLATFORM`, `DEV_CONFIG`, `DEV_STAGE`) and the operator's
    # arguments appended, under the project's activation — `shadowenv
    # exec` over this side's `.shadowenv.d`, the lisps `dev deps install`
    # wrote, so the locked deps' binaries are on PATH whether the launch is
    # native, inside the container (where no shell hook ever ran) or on a
    # runner. The same seam a project command runs through
    # (Cli::CommandRunner), applied by dev rather than left to the shell.
    #
    # The script owns what executes and its invariants (the project file,
    # `-NullRHI`); dev owns where it runs and what a failure means: the
    # process's exit status, carried out as dev's own.
    #
    # The project root, the shell and the shadowenv are fixed for a
    # checkout and so are constructor-owned; the build and the arguments
    # are per call.
    class ScriptLauncher
      extend T::Sig
      include Launcher

      # The launch ended other than with exit 0; carries the status so the
      # CLI boundary exits with it rather than with a status of dev's own.
      class LaunchFailedError < RuntimeError
        extend T::Sig

        # What the shell reports for a child a signal killed.
        SIGNAL_EXIT_BASE = 128

        sig { returns(Integer) }
        attr_reader :exit_status

        # @param message [String]
        # @param status [Process::Status] how the launch ended
        sig { params(message: String, status: Process::Status).void }
        def initialize(message, status:)
          @exit_status = T.let(status.signaled? ? SIGNAL_EXIT_BASE + T.must(status.termsig) : T.must(status.exitstatus), Integer)
          super(message)
        end
      end

      # @return [String] the `run:` command line as declared
      sig { returns(String) }
      attr_reader :command

      # @param command [String] the target's `run:` command, a shell command
      # @param project_root [Pathname] where the command runs
      # @param shell [Shell]
      # @param shadowenv [ProjectShadowenv] this side's activation
      sig { params(command: String, project_root: Pathname, shell: Shell, shadowenv: ProjectShadowenv).void }
      def initialize(command:, project_root:, shell: Shell.new, shadowenv: ProjectShadowenv.new(project_root))
        @command = command
        @project_root = project_root
        @shell = shell
        @shadowenv = shadowenv
      end

      # @param target [Target]
      # @param stage [Pathname] the build's stage, handed to the command as `DEV_STAGE`
      # @param args [Array<String>] appended to the command line, each quoted as one word
      # @return [void]
      # @raise [LaunchFailedError]
      # @raise [Shell::SpawnError]
      sig { override.params(target: Target, stage: Pathname, args: T::Array[String]).void }
      def launch(target, stage, args)
        argv = ["shadowenv", "exec", "--dir", @shadowenv.search_root.to_s, "--", "sh", "-c", command_line(args)]
        status = @shell.run(argv, chdir: @project_root, env: ScriptEnv.for_run(target, stage:))
        return if status.success?

        raise LaunchFailedError.new("run script `#{@command}` for #{target} #{Shell.describe(status)}", status:)
      end

      # The declaration as `dev help` renders it: the line itself.
      sig { override.returns(String) }
      def to_s
        @command
      end

      private

      # @param args [Array<String>] the operator's words after `--`
      # @return [String] the `run:` line with each word appended quoted
      sig { params(args: T::Array[String]).returns(String) }
      def command_line(args)
        return @command if args.empty?

        "#{@command} #{args.shelljoin}"
      end
    end
  end
end
