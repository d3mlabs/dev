# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/run_command"
require "dev/cli/command"
require "dev/cli/flag_vocabulary"
require "dev/cli/lifecycle_executor"
require "dev/cli/parsed_args"
require "dev/lifecycle"

module Dev
  module Cli
    module Builtins
      # `dev test [-- <arg>…]` / `dev style [-- <arg>…]` where dev.yml
      # declares the check with `target:` (CheckParser): the verb is
      # `dev run <target>` under the check's name. It takes `run`'s flags
      # and the words after `--`, spells `run <target> [<flags>] [-- <arg>…]`
      # from them and runs the one `run` instance through the lifecycle
      # executor — so the target is made first (the install of what its
      # closure demands, its dependencies, its builder), launched where it
      # is placed, and the verb exits with the process's status, exactly as
      # `dev run <target>` would. Nothing of the check lives here but the
      # name: what the target does when run is its declaration's `run:`.
      #
      # The Runner registers one per check once the project declares
      # targets, in the place the plain `test:`/`style:` command would
      # have had; a check this dev could not read is a FaultedVerbCommand.
      class CheckVerbCommand < BuiltinCommand
        extend T::Sig

        # A word before `--`: the check names its target, so the verb takes
        # none of its own.
        class UnexpectedArgumentError < ArgumentError; end

        # @param verb [String] the check's name (`test`, `style`)
        # @param pattern [Lifecycle::TargetPattern] the target the check runs, as dev.yml named it
        # @param run [RunCommand] the project's `run`, which this verb is
        # @param executor [LifecycleExecutor] runs `run` end to end
        # @param vocabulary [FlagVocabulary] parses the spelled argv against `run`
        sig do
          params(
            verb: String,
            pattern: Lifecycle::TargetPattern,
            run: RunCommand,
            executor: LifecycleExecutor,
            vocabulary: FlagVocabulary,
          ).void
        end
        def initialize(verb:, pattern:, run:, executor: LifecycleExecutor.new, vocabulary: FlagVocabulary.new)
          super()
          @verb = verb
          @pattern = pattern
          @run = run
          @executor = executor
          @vocabulary = vocabulary
        end

        sig { override.returns(String) }
        def desc
          "Run `#{@pattern}` (`dev run #{@pattern}`): the project's #{@verb} check"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Lifecycle
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "[#{FlagVocabulary::TERMINATOR} <arg>…]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "arg", optional: true, repeated: true,
              desc: "the words after `#{FlagVocabulary::TERMINATOR}`, appended to the target's `run:` command as given",
            ),
          ]
        end

        # `run`'s flags, since the verb is `run`: `--no-build`, the dispatch
        # flags.
        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          @run.flags
        end

        # Spell `run <target>` from the check's argv and run it.
        #
        # @param args [Cli::ParsedArgs] parsed against `run`'s flags
        # @param context [ExecutionContext]
        # @return [void]
        # @raise [UnexpectedArgumentError] a word before `--`
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          stray = args.before_terminator.positionals
          unless stray.empty?
            raise UnexpectedArgumentError,
              "dev #{@verb}: unexpected argument '#{stray.first}' — the check runs `#{@pattern}`; " \
                "words for its command go after `#{FlagVocabulary::TERMINATOR}`"
          end

          @executor.execute(@run, args: @vocabulary.parse(@run, path: [RunCommand::NAME], args: run_words(args)), context:)
        end

        private

        # `<target> [<run flags>] [-- <arg>…]`: the check's argv as `run`'s.
        #
        # @param args [Cli::ParsedArgs]
        # @return [Array<String>]
        sig { params(args: Cli::ParsedArgs).returns(T::Array[String]) }
        def run_words(args)
          words = [@pattern.name, *args.spelling(@run.flags)]
          words.push(FlagVocabulary::TERMINATOR).concat(args.trailing) unless args.trailing.empty?
          words
        end
      end
    end
  end
end
