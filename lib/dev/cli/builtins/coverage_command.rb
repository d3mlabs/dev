# typed: strict
# frozen_string_literal: true

require "dev/cli/command"
require "dev/coverage"

module Dev
  module Cli
    module Builtins
      # `dev coverage [--base <ref>]`: the patch-coverage gate — each line
      # the branch adds or changes, judged against the report `dev test`
      # wrote; every uncovered one printed as `path:line`, exit 1 when
      # there is any. The same verb at a terminal and as a step of the CI
      # job, where the lines are also annotated on the diff. A project
      # builtin: the report and the diff are the enclosing repository's.
      # What it prints, and the other exits (no report, an unjudged line,
      # `coverage: false`), are Dev::Coverage::Accessor's.
      class CoverageCommand < BuiltinCommand
        extend T::Sig

        BASE_FLAG = "--base"

        # The verb takes no positional: the patch is the working tree's.
        class UnexpectedArgumentError < ArgumentError; end

        # @param accessor [Dev::Coverage::Accessor] over the project's
        #   declaration, root and git, composed by the Runner
        sig { params(accessor: Dev::Coverage::Accessor).void }
        def initialize(accessor:)
          super()
          @accessor = accessor
        end

        sig { override.returns(String) }
        def desc
          "Judge the lines this branch adds or changes against the coverage report dev test wrote"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Workflow
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(
              BASE_FLAG, takes_value: true,
              desc: "the ref to judge against (default: #{Dev::Coverage::GitPatch::DEFAULT_BASES.join(", else ")}); " \
                "the patch starts at its merge-base with HEAD, or at the ref itself when the history holds none",
            ),
          ]
        end

        # Reads a report and git, nothing of the dependency state; the
        # suite that wrote the report already passed the guard.
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          stray = args.positionals
          unless stray.empty?
            raise UnexpectedArgumentError,
              "dev coverage: unexpected argument '#{stray.first}' — the patch is this working tree's; " \
                "#{BASE_FLAG} <ref> names what it is judged against"
          end

          @accessor.check(base: args.value(BASE_FLAG))
        end
      end
    end
  end
end
