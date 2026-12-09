# typed: strict
# frozen_string_literal: true

require "stringio"
require "dev/cli/command"
require "dev/cli/deploy_selector"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
require "dev/lifecycle"
require "dev/cli/lifecycle_executor"
require_relative "../flag_vocabulary"
require_relative "deploy_command"
require_relative "deploy_status_command"

module Dev
  module Cli
    module Builtins
      # `dev deploy`, the node heading the channels:
      # `dev deploy <channel> …` reaches a child (DeployCommand) and
      # `dev deploy status` the ledger's reader (DeployStatusCommand), as
      # with any node; what the node itself runs is the **fan-out** —
      # `dev deploy --release <version>` with no channel named ships the
      # release to every channel in turn, in declaration order, each as
      # `dev deploy <channel> --release <version>` run as itself through the
      # LifecycleExecutor (the way `release` runs `package`): the same
      # selection, dispatch, record and report per channel, headed by the
      # invocation it stands for. The first channel that refuses — a release
      # carrying no archive it accepts, a protocol that fails — ends the
      # fan-out there, the earlier channels deployed; the error names the
      # channel, and the fix is to name the channels to ship to. Nothing
      # fans out from the store: working artifacts are one channel's
      # business at a time, so bare `dev deploy` is refused with the shape
      # of the verb, as is a word that names no channel. A word naming a
      # publisher dependencies.rb offers that dev.yml does not declare is
      # refused with the declaration it would need (dev#552): the offer is
      # the usage's footer, never a channel.
      #
      # The flags are the ones every channel reads the same way — the
      # release, `--dry-run`, the runner — carried to each child by their
      # spelling; `--config`, `--allow-stale` and `--force` qualify one
      # channel's selection (a config one channel's builds lack would refuse
      # the whole fan-out) and are not declared here. The dispatch is native:
      # each channel resolves its own.
      class DeployAllCommand < LifecycleCommand
        extend T::Sig

        NAME = DeployCommand::NAME

        # The flags every channel shares: the release and the rehearsal.
        FLAGS = T.let(
          DeployCommand::SELECTION_FLAGS.select { |flag| [DeploySelector::RELEASE_FLAG, DeployCommand::DRY_RUN_FLAG].include?(flag.name) }.freeze,
          T::Array[Cli::Flag],
        )

        # Bare `dev deploy`, or with flags but no `--release`: the store
        # ships one channel at a time, so there is nothing to fan out.
        class NoChannelError < ArgumentError; end

        # A positional that is no channel's name (`dev deploy foo`).
        class UnknownChannelError < ArgumentError; end

        # A positional naming a publisher the lock offers that dev.yml
        # declares no channel for (`dev deploy brew` with brew undeclared).
        class UndeclaredChannelError < ArgumentError; end

        # What `before` resolves: the release, the words each channel runs
        # with, and whether they ship.
        class FanOutEnv < T::Struct
          const :tag, Lifecycle::ReleaseTag
          const :words, T::Array[String]
          const :dry_run, T::Boolean
        end

        Env = type_member { { fixed: FanOutEnv } }

        # @param channels [Hash{String => DeployCommand}] one per channel, in declaration order
        # @param status [DeployStatusCommand] the ledger's reader, the last child
        # @param offered [Array<String>] the publishers dependencies.rb offers
        #   that dev.yml declares no channel for (ChannelBinder#offered)
        # @param executor [LifecycleExecutor] runs each channel as itself
        # @param vocabulary [Cli::FlagVocabulary] parses the carried words against each channel's flags
        sig do
          params(
            channels: T::Hash[String, DeployCommand],
            status: DeployStatusCommand,
            offered: T::Array[String],
            executor: LifecycleExecutor,
            vocabulary: Cli::FlagVocabulary,
          ).void
        end
        def initialize(channels:, status:, offered: [], executor: LifecycleExecutor.new, vocabulary: Cli::FlagVocabulary.new)
          super(children: T.let(channels.merge(DeployStatusCommand::NAME => status), T::Hash[String, Command]))
          @channels = channels
          @offered = offered
          @executor = executor
          @vocabulary = vocabulary
        end

        sig { override.returns(String) }
        def desc
          "Ship archives to a channel, or a release to every channel\n" \
            "Each channel below selects from the store of the host it runs on (testing track), or with --release from that " \
            "release's verified archives (live track); never builds, and lists the builds it accepts and its protocol. " \
            "`deploy --release` with no channel ships the release to every channel in turn; " \
            "`deploy status` reads what each channel carries."
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          FLAGS + DispatchResolver::FLAGS
        end

        # The offer: what the project could ship through once declared.
        sig { override.returns(T.nilable(String)) }
        def footer
          return nil if @offered.empty?

          "Also available from dependencies.rb, not declared under `deploy:` in dev.yml: #{@offered.join(", ")}"
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).returns(Dispatch::Outcome[FanOutEnv]) }
        def before(args:, context:)
          _ = context
          word = args.positionals.first
          refuse_word!(word) if word

          version = args.value(DeploySelector::RELEASE_FLAG)
          if version.nil?
            raise NoChannelError,
              "deploy ships to one channel at a time from the store — `dev deploy <channel> [BUILD]` (channels: #{@channels.keys.join(", ")}); " \
                "only `dev deploy #{DeploySelector::RELEASE_FLAG} <version>` ships to every channel"
          end

          tag = Lifecycle::ReleaseTag.new(version)
          words = args.spelling(flags)
          # Each channel resolves its own dispatch, so this one is
          # native and its invocation is never spoken to a host.
          Dispatch::Native.new.dispatch(Lifecycle::VerbInvocation.new(words: [NAME, *words])) do
            FanOutEnv.new(tag:, words:, dry_run: args.flag?(DeployCommand::DRY_RUN_FLAG))
          end
        end

        sig { override.params(env: FanOutEnv, context: ExecutionContext).void }
        def seam(env, context:)
          @channels.each do |name, channel|
            context.ui.note("{{bold:#{NAME} #{name} #{env.words.join(" ")}}}")
            @executor.execute(channel, args: @vocabulary.parse(channel, path: [NAME, name], args: env.words), context:)
          end
        end

        sig { override.params(env: FanOutEnv, context: ExecutionContext).void }
        def after(env, context:)
          count = @channels.size == 1 ? "1 channel" : "#{@channels.size} channels"
          head = env.dry_run ? "#{env.tag} would ship" : "{{v}} {{bold:#{env.tag} shipped}}"
          context.ui.note("#{head} to #{count}: #{@channels.keys.join(", ")}")
        end

        private

        # @param word [String] a positional that reached the node, so no child's name
        # @raise [UndeclaredChannelError] the word is an offered publisher, undeclared
        # @raise [UnknownChannelError] otherwise
        sig { params(word: String).void }
        def refuse_word!(word)
          channels = "channels: #{@channels.keys.join(", ")}"
          if @offered.include?(word)
            raise UndeclaredChannelError,
              "'#{word}' is available from dependencies.rb but not declared under `deploy:` in dev.yml (#{channels}) — " \
                "to ship there, declare it:\n  deploy:\n    commands:\n      #{word}:\n        targets: [<build>]"
          end

          raise UnknownChannelError, "'#{word}' is not a channel (#{channels}); `dev deploy <channel> [BUILD]`"
        end
      end
    end
  end
end
