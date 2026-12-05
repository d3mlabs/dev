# typed: strict
# frozen_string_literal: true

require "pathname"
# Target appears in a signature only; as for Builder, requiring target.rb
# here would close a load cycle through TargetDeclaration. `dev/lifecycle` loads both.

module Dev
  module Lifecycle
    # The port between dev and what executes a build: given a build and
    # its stage, run it, with the arguments the operator appended. What
    # runs is the target's business — the stage's own binary, or a
    # dependency's loading the stage (an engine's editor loading a plugin,
    # a game server loading a mod); dev owns where it runs (the build's
    # placement), what it runs with (the build's env, the locked deps
    # activated) and what a failure means (the process's exit status).
    #
    # Spawn-and-wait: the verb reports the exit afterwards, and the launch
    # inherits dev's stdio, so a launcher never runs under a spinner.
    #
    # ScriptLauncher is the target's `run:` script, reading the build from
    # `DEV_*`. There is no identity launcher: a target that declares no
    # `run:` is not runnable (TargetDeclaration#runnable?), and `dev run` refuses it.
    module Launcher
      extend T::Sig
      extend T::Helpers
      include Kernel
      abstract!

      # Execute the build.
      #
      # @param target [Target] what to run
      # @param stage [Pathname] the build's stage, as `dev build` left it
      # @param args [Array<String>] what the operator typed after `--`,
      #   appended to the launch verbatim
      # @return [void]
      sig { abstract.params(target: Target, stage: Pathname, args: T::Array[String]).void }
      def launch(target, stage, args); end

      # The declaration as `dev help` renders it.
      sig { abstract.returns(String) }
      def to_s; end
    end
  end
end
