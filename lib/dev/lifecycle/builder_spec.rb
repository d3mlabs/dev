# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # What a target declares for its Builder port: `builder: <command>`, a
    # script, or a built-in's name — `fleet`, bare or as `{ fleet: { pools:
    # <path> } }` (plans#105). A target declaring none gets the identity
    # builder: the checkout's tracked files are its stage.
    #
    # A declaration, not the port: Ports turns it into a Builder for this
    # checkout. Sealed, so the composition matches exhaustively.
    module BuilderSpec
      extend T::Sig
      extend T::Helpers
      include Kernel
      abstract!
      sealed!

      # The declaration as `dev help` renders it.
      sig { abstract.returns(String) }
      def to_s; end

      # `builder: <command>` — a shell command run at the project root with
      # the build in its env (ScriptEnv).
      class Script < T::Struct
        extend T::Sig
        include BuilderSpec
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

      # `builder: fleet` — dev's fleet builder: the stage is the plan a
      # pools file and the lock derive to (Dev::Fleet::Builder). `pools:`
      # names the file, relative to the project root; `pools.yml` when
      # omitted.
      class Fleet < T::Struct
        extend T::Sig
        include BuilderSpec
        include Dev::ValueEquality::Derived

        NAME = "fleet"

        # The one option: the pools file's path, relative to the project root.
        POOLS_KEY = "pools"
        POOLS_DEFAULT = "pools.yml"

        const :pools, Pathname, default: Pathname.new(POOLS_DEFAULT)

        sig { override.returns(String) }
        def to_s
          pools.to_s == POOLS_DEFAULT ? NAME : "#{NAME} (pools: #{pools})"
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [pools]
        end
      end

      # The names a `builder:` may carry; any other string is a script.
      BUILTIN_NAMES = T.let([Fleet::NAME].freeze, T::Array[String])
    end
  end
end
