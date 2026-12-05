# typed: strict
# frozen_string_literal: true

require "pathname"
require "stringio"
require "dev/cli/build_dispatcher"
require "dev/cli/build_listing"
require "dev/cli/build_selector"
require "dev/cli/command"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
require "dev/cli/flag_vocabulary"
require "dev/lifecycle"

module Dev
  module Cli
    module Builtins
      # `dev run [<build>] [--target T] [--platform P] [--config C] [-- <arg>…]`:
      # execute one build's stage through its target's `run:`, where the
      # build is placed. The verb exists iff the project declares
      # `targets:`, and acts on one build, named as `build` names it (the
      # selector spells the positional); a target with no `run:` has
      # nothing to execute and is refused by name. The words after `--` go
      # to the command untouched.
      #
      # `run` does not imply `build`: it executes the stage `dev build`
      # left, and refuses a build with none — a project command spells the
      # loop (`test: run: dev build app && dev run app`), and the verb
      # exits with the process's status.
      #
      # The stage: `before` consumes the argv into the build (BuildSelector,
      # over the words before `--`), refuses a target without `run:`, then
      # resolves where it runs (BuildDispatcher — the same placement
      # `build` uses) and, unless a host was named, refuses a placement
      # that cannot execute the build's platform (an image that
      # cross-produces win64 runs no win64 binary), naming the channel that
      # ships it to one that can; the dispatch gets the verb's invocation
      # (`run <build> -- <arg>…`, fully qualified, for a remote host) and
      # the env for a seam that runs here; the seam is the launcher,
      # running the command at the project root with the build's env
      # contract and the locked deps activated; `after` reports.
      class RunCommand < LifecycleCommand
        extend T::Sig

        NAME = "run"

        # `run` reached a target that declares no `run:`.
        class NotRunnableError < ArgumentError; end

        # `run` reached a build whose stage `dev build` has not left.
        class NotBuiltError < ArgumentError; end

        # The build's placement does not execute its platform, and no host
        # was named to send it to.
        class NoExecutingHostError < RuntimeError; end

        # What `before` resolves and the seam and `after` read.
        class RunEnv < T::Struct
          const :build, Lifecycle::Build
          const :stage, Pathname
          const :launcher, Lifecycle::Launcher
          const :args, T::Array[String]
        end

        Env = type_member { { fixed: RunEnv } }

        # @param selector [BuildSelector] argv → the build
        # @param dispatcher [BuildDispatcher] the build → where it runs
        # @param listing [BuildListing] what the usage and completion list
        # @param ports [Lifecycle::Ports] the targets' launchers
        # @param store [Lifecycle::Store] where the stage is
        # @param channels [Array<Lifecycle::Channel>] the project's channels
        #   with a protocol; the ones accepting a build are what the refusal
        #   of an unexecutable placement names
        # @param out [IO, StringIO]
        sig do
          params(
            selector: BuildSelector,
            dispatcher: BuildDispatcher,
            listing: BuildListing,
            ports: Lifecycle::Ports,
            store: Lifecycle::Store,
            channels: T::Array[Lifecycle::Channel],
            out: T.any(IO, StringIO),
          ).void
        end
        def initialize(selector:, dispatcher:, listing:, ports:, store:, channels: [], out: $stdout)
          super()
          @selector = selector
          @dispatcher = dispatcher
          @listing = listing
          @ports = ports
          @store = store
          @channels = channels
          @out = out
          @note = T.let(->(build) { executability_note(build) }, BuildListing::Note)
        end

        sig { override.returns(String) }
        def desc
          "Run a build's stage through its target's `run:`, where the build is placed\n" \
            "Executes the stage `dev build` left, with the build's env contract and the locked deps activated; " \
            "the words after `--` go to the command; exits with its status."
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "[<build>] [#{FlagVocabulary::TERMINATOR} <arg>…]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            @selector.positional,
            Cli::Positional.new(
              "arg", optional: true, repeated: true,
              desc: "the words after `#{FlagVocabulary::TERMINATOR}`, appended to the `run:` command as given",
            ),
          ]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          BuildSelector::FLAGS + DispatchResolver::FLAGS
        end

        # Nothing to list when no target declares a `run:`: the section is
        # absent rather than headed and empty.
        sig { override.returns(T.nilable(Listing)) }
        def listing
          targets = runnable_targets
          return nil if targets.empty?

          @listing.listing(targets:, note: @note)
        end

        sig { override.params(words: T::Array[String]).returns(T::Array[String]) }
        def completions(words)
          _ = words
          @listing.completions(targets: runnable_targets)
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).returns(Dispatch::Outcome[RunEnv]) }
        def before(args:, context:)
          _ = context
          build = @selector.select(args.before_terminator)
          assert_runnable!(build.target)
          runner = args.value(DispatchResolver::RUNNER_FLAG)
          container = args.flag?(DispatchResolver::CONTAINER_FLAG)
          # A build sent to a named host executes there or not; the
          # placement's own environment is what is checked otherwise.
          assert_executable!(build) unless runner || container
          dispatch = @dispatcher.dispatch_for(build, runner:, container:)
          dispatch.dispatch(invocation(build, args.trailing)) do
            RunEnv.new(build:, stage: stage!(build), launcher: @ports.launcher_for(build.target), args: args.trailing)
          end
        end

        sig { override.params(env: RunEnv, context: ExecutionContext).void }
        def seam(env, context:)
          _ = context
          env.launcher.launch(env.build, env.stage, env.args)
        end

        sig { override.params(env: RunEnv, context: ExecutionContext).void }
        def after(env, context:)
          _ = context
          @out.puts "ran #{env.build} (#{env.launcher})"
        end

        private

        # The verb as a remote host runs it: the build fully qualified and
        # the trailing words behind the terminator again, so the host's
        # `run` reads them as this one did.
        #
        # @param build [Lifecycle::Build]
        # @param trailing [Array<String>] the words after `--`
        # @return [Lifecycle::VerbInvocation]
        sig { params(build: Lifecycle::Build, trailing: T::Array[String]).returns(Lifecycle::VerbInvocation) }
        def invocation(build, trailing)
          words = [NAME, build.name]
          words.concat([FlagVocabulary::TERMINATOR, *trailing]) unless trailing.empty?
          Lifecycle::VerbInvocation.new(words:)
        end

        # @return [Array<Lifecycle::Target>] the targets `run` acts on
        sig { returns(T::Array[Lifecycle::Target]) }
        def runnable_targets
          @selector.targets.select(&:runnable?)
        end

        # @param target [Lifecycle::Target]
        # @return [void]
        # @raise [NotRunnableError]
        sig { params(target: Lifecycle::Target).void }
        def assert_runnable!(target)
          return if target.runnable?

          raise NotRunnableError,
            "target '#{target}' declares no `run:` — nothing executes its builds; " \
              "declare `run: <command>` under the target to run one"
        end

        # The stage `dev build` left, refused when there is none: `run`
        # never builds.
        #
        # @param build [Lifecycle::Build]
        # @return [Pathname]
        # @raise [NotBuiltError]
        sig { params(build: Lifecycle::Build).returns(Pathname) }
        def stage!(build)
          stage = @store.stage_dir(build)
          return stage if stage.directory?

          raise NotBuiltError, "`#{build}` has no stage at #{stage}: `run` does not build — `dev build #{build}` first"
        end

        # Refuse a build whose placement cannot execute its platform,
        # naming the channel that ships it to a host that can.
        #
        # @param build [Lifecycle::Build]
        # @return [void]
        # @raise [NoExecutingHostError]
        # @raise [BuildDispatcher::UnboundTargetError]
        sig { params(build: Lifecycle::Build).void }
        def assert_executable!(build)
          return if @dispatcher.executes?(build)

          raise NoExecutingHostError,
            "no host here can execute #{build.platform}: `#{build}` is placed on #{@dispatcher.placement_for(build).name}, " \
              "which is not a #{build.platform} environment#{shipping_clause(build)}"
        end

        # The listing's caveat on a build `run` cannot execute here.
        #
        # @param build [Lifecycle::Build]
        # @return [String, nil]
        sig { params(build: Lifecycle::Build).returns(T.nilable(String)) }
        def executability_note(build)
          return nil if @dispatcher.executes?(build)

          "(no #{build.platform} host here#{shipping_clause(build)})"
        end

        # `; deploy <channel> ships it to one that can` for the first
        # channel accepting the build; empty when none does.
        #
        # @param build [Lifecycle::Build]
        # @return [String]
        sig { params(build: Lifecycle::Build).returns(String) }
        def shipping_clause(build)
          channel = @channels.find { |candidate| candidate.accepts?(build) }
          return "" if channel.nil?

          "; `dev deploy #{channel}` ships it to one that can"
        end
      end
    end
  end
end
