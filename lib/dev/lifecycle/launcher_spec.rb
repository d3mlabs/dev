# typed: strict
# frozen_string_literal: true

require_relative "../value_equality"

module Dev
  module Lifecycle
    # What a target declares for its Launcher port: `run: <command>`, a
    # script (dev has no built-in launcher to name). A target declaring
    # none has no run: `dev run` refuses it by name — unlike the builder,
    # there is no identity form, since nothing says what a stage executes.
    #
    # A declaration, not the port: Ports turns it into a Launcher for this
    # checkout. Sealed, so the composition matches exhaustively.
    module LauncherSpec
      extend T::Sig
      extend T::Helpers
      include Kernel
      abstract!
      sealed!

      # The declaration as `dev help` renders it.
      sig { abstract.returns(String) }
      def to_s; end

      # `run: <command>` — a shell command run at the project root with the
      # build in its env (ScriptEnv) and the arguments after `--` appended.
      class Script < T::Struct
        extend T::Sig
        include LauncherSpec
        include Dev::ValueEquality::Derived

        const :command, String

        sig { override.returns(String) }
        def to_s
          command
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [command]
        end
      end
    end
  end
end
