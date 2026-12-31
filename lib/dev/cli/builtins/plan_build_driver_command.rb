# typed: strict
# frozen_string_literal: true

require "stringio"
require "dev/cli/builtins/plan_drive_command"
require "dev/cli/command"

module Dev
  module Cli
    module Builtins
      # `dev plan build-driver …` — retired (plans#139, *one driver per
      # tree*), kept one release as an alias that drives nothing. It was
      # two things: the hidden verb every local driver process ran as, and
      # the verb the in-process executor spawned for a sub-plan's own
      # driver. The first is `dev plan drive` now (PlanDriveCommand), which
      # `build --local`, `build --watch` and `open` spawn; the second has
      # no replacement — a sub-plan is derived from its nodes and never
      # started, so there is no sub-plan driver to start. The spelling
      # still parses its old flags, says so on stderr and exits 0, so a
      # caller from before the rename — an older dev's watcher, a hand —
      # learns the replacement rather than a usage error or a second
      # driver; the next release drops it.
      class PlanBuildDriverCommand < BuiltinCommand
        extend T::Sig

        DEPRECATION = "dev plan build-driver is deprecated and drives nothing: a sub-plan is derived from its nodes and never started " \
          "(plans#139, one driver per tree), and the local driver's own process is `dev plan drive`, which `dev plan build --local`, " \
          "`--watch` and `dev plan open` start for you. The spelling is dropped next release."

        # @param err [IO, StringIO] where the deprecation goes — stderr,
        #   never stdout: a caller that captured a driver's stdout as its
        #   log reads no prose there
        sig { params(err: T.any(IO, StringIO)).void }
        def initialize(err: $stderr)
          super()
          @err = err
          # The replacement's shape, so the old spelling parses exactly what it did.
          @replacement = T.let(PlanDriveCommand.new, PlanDriveCommand)
        end

        sig { override.returns(String) }
        def desc
          "Deprecated: drives nothing — the local driver's process is `dev plan drive`; a sub-plan is derived, never started"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Workflow
        end

        sig { override.returns(T::Boolean) }
        def hidden?
          true
        end

        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          @replacement.synopsis
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          @replacement.positionals
        end

        # The old flags, so the old spelling parses: the values are never read.
        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          @replacement.flags
        end

        # @param args [Cli::ParsedArgs] whatever the old spelling carried; unread
        # @param context [ExecutionContext] unused: nothing is driven
        # @return [void]
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          @err.puts DEPRECATION
        end
      end
    end
  end
end
