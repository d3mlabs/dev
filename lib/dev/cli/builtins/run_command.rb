# typed: strict
# frozen_string_literal: true

require "pathname"
require "stringio"
require "dev/cli/builtins/build_command"
require "dev/cli/target_dispatcher"
require "dev/cli/target_listing"
require "dev/cli/target_selector"
require "dev/cli/command"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
require "dev/cli/flag_vocabulary"
require "dev/lifecycle"

module Dev
  module Cli
    module Builtins
      # `dev run [<target>] [--no-build] [-- <arg>…]`: build one target's
      # stage through its declaration's builder, then execute it through
      # the declaration's `run:`, where the target is placed. The verb
      # exists iff the project declares `targets:`, and acts on one
      # target, named as `build` names it (the selector spells the
      # positional); a declaration with no `run:` has nothing to execute
      # and is refused by name. The words after `--` go to the command
      # untouched, and the verb exits with the process's status.
      #
      # `run` implies `build`, as `package` does: the target is made first
      # (BuildCommand#make — the install of what its closure demands, its
      # dependencies, then its builder, which owns its incrementality, so
      # a no-change rerun is its no-op) unless `--no-build` says to run
      # the stage as it is, which then must exist: nothing of `build`
      # runs then, the install included. The make and the launcher run in
      # one placement, so a run that leaves the machine crosses once.
      #
      # Between the make and the launch, the target's peers are placed:
      # the pins its archive would export, into the runtime its closure
      # pins that executes here (Lifecycle::RuntimePeers — the ficsit mods
      # a plugin was built against into the `steam` depot's
      # `FactoryGame/Mods/`), idempotent on each pin's hash, so a run loop
      # places a peer once per lock. Under `--no-build` as well: the
      # peers are the lock's, not the stage's, and the runtime is what the
      # launch loads.
      #
      # The stage: `before` consumes the argv into the target
      # (TargetSelector, over the words before `--`), refuses a declaration
      # without `run:`, then resolves where it runs (TargetDispatcher — the
      # same placement `build` uses) and, unless a host was named, refuses
      # a placement that cannot execute the target's platform (an image
      # that cross-produces win64 runs no win64 binary), naming the channel
      # that ships it to one that can; the dispatch gets the verb's
      # invocation (`run <target> [--no-build] -- <arg>…`, fully qualified,
      # for a remote host) and the env for a seam that runs here; the seam
      # is the make when it runs, then the launcher, running the
      # command at the project root with the target's env contract and
      # the locked deps activated; `after` reports the run, and any
      # deprecation the builder has to tell.
      class RunCommand < LifecycleCommand
        extend T::Sig

        NAME = "run"
        NO_BUILD_FLAG = "--no-build"

        # `run` reached a target whose declaration has no `run:`.
        class NotRunnableError < ArgumentError; end

        # `--no-build` was given for a target with no stage to run.
        class NotBuiltError < ArgumentError; end

        # The target's placement does not execute its platform, and no host
        # was named to send it to.
        class NoExecutingHostError < RuntimeError; end

        # What `before` resolves and the seam and `after` read.
        class RunEnv < T::Struct
          const :target, Lifecycle::Target
          const :stage, Pathname
          const :builder, Lifecycle::Builder
          const :launcher, Lifecycle::Launcher
          const :args, T::Array[String]
          # Whether `--no-build` left the stage as it is.
          const :build_skipped, T::Boolean
        end

        Env = type_member { { fixed: RunEnv } }

        # @param selector [TargetSelector] argv → the target
        # @param dispatcher [TargetDispatcher] the target → where it runs
        # @param listing [TargetListing] what the usage and completion list
        # @param ports [Lifecycle::Ports] the declarations' builders and launchers
        # @param store [Lifecycle::Store] where the stage goes
        # @param build [BuildCommand] what makes the stage before the launch
        # @param peers [Lifecycle::RuntimePeers] what places the target's
        #   peers into its runtime before the launch
        # @param channels [Array<Lifecycle::Channel>] the project's channels
        #   with a protocol; the ones accepting a target are what the refusal
        #   of an unexecutable placement names
        # @param out [IO, StringIO]
        sig do
          params(
            selector: TargetSelector,
            dispatcher: TargetDispatcher,
            listing: TargetListing,
            ports: Lifecycle::Ports,
            store: Lifecycle::Store,
            build: BuildCommand,
            peers: Lifecycle::RuntimePeers,
            channels: T::Array[Lifecycle::Channel],
            out: T.any(IO, StringIO),
          ).void
        end
        def initialize(selector:, dispatcher:, listing:, ports:, store:, build:, peers:, channels: [], out: $stdout)
          super()
          @selector = selector
          @dispatcher = dispatcher
          @listing = listing
          @ports = ports
          @store = store
          @build = build
          @peers = peers
          @channels = channels
          @out = out
          @note = T.let(->(target) { executability_note(target) }, TargetListing::Note)
        end

        sig { override.returns(String) }
        def desc
          "Run a target's stage through its `run:`, where the target is placed\n" \
            "Builds first (#{NO_BUILD_FLAG} runs the stage as it is), then executes it with the target's env contract " \
            "and the locked deps activated; the words after `--` go to the command; exits with its status."
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "[<target>] [#{FlagVocabulary::TERMINATOR} <arg>…]"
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
          TargetSelector::FLAGS + [Cli::Flag.new(NO_BUILD_FLAG, desc: "run the stage as it is, without building first")] +
            DispatchResolver::FLAGS
        end

        # Nothing to list when no declaration has a `run:`: the section is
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
          runner = args.value(DispatchResolver::RUNNER_FLAG)
          container = args.flag?(DispatchResolver::CONTAINER_FLAG)
          no_build = args.flag?(NO_BUILD_FLAG)
          target = @selector.select(args.before_terminator) do |candidates|
            executable_among(runnable!(candidates), forced: !runner.nil? || container)
          end
          # A target sent to a named host executes there or not; the
          # placement's own environment is what is checked otherwise.
          assert_executable!(target) unless runner || container
          dispatch = @dispatcher.dispatch_for(target, runner:, container:)
          dispatch.dispatch(invocation(target, args.trailing, no_build:)) do
            RunEnv.new(
              target:,
              stage: no_build ? stage!(target) : @store.stage_dir(target),
              builder: @ports.builder_for(target.declaration),
              launcher: @ports.launcher_for(target.declaration),
              args: args.trailing,
              build_skipped: no_build,
            )
          end
        end

        sig { override.params(env: RunEnv, context: ExecutionContext).void }
        def seam(env, context:)
          @build.make(env.target, env.stage, env.builder, context:) unless env.build_skipped
          @peers.place(env.target).each { |placed| context.ui.note("{{v}} peer #{placed}") }
          env.launcher.launch(env.target, env.stage, env.args)
        end

        sig { override.params(env: RunEnv, context: ExecutionContext).void }
        def after(env, context:)
          _ = context
          @out.puts "ran #{env.target} (#{env.launcher})"
        end

        private

        # The verb as a remote host runs it: the target fully qualified,
        # the one flag the seam reads kept, and the trailing words behind
        # the terminator again, so the host's `run` reads them as this one
        # did.
        #
        # @param target [Lifecycle::Target]
        # @param trailing [Array<String>] the words after `--`
        # @param no_build [Boolean]
        # @return [Lifecycle::VerbInvocation]
        sig { params(target: Lifecycle::Target, trailing: T::Array[String], no_build: T::Boolean).returns(Lifecycle::VerbInvocation) }
        def invocation(target, trailing, no_build:)
          words = [NAME, target.name]
          words << NO_BUILD_FLAG if no_build
          words.concat([FlagVocabulary::TERMINATOR, *trailing]) unless trailing.empty?
          Lifecycle::VerbInvocation.new(words:)
        end

        # @return [Array<Lifecycle::TargetDeclaration>] the declarations `run` acts on
        sig { returns(T::Array[Lifecycle::TargetDeclaration]) }
        def runnable_targets
          @selector.declarations.select(&:runnable?)
        end

        # The candidates `run` can act on: those of a declaration with a
        # `run:`. None at all is the refusal, naming what was asked.
        #
        # @param candidates [Array<Lifecycle::Target>] what the name admits
        # @return [Array<Lifecycle::Target>]
        # @raise [NotRunnableError]
        sig { params(candidates: T::Array[Lifecycle::Target]).returns(T::Array[Lifecycle::Target]) }
        def runnable!(candidates)
          runnable = candidates.select { |target| target.declaration.runnable? }
          return runnable unless runnable.empty?

          silent = candidates.map(&:declaration).uniq
          raise NotRunnableError,
            "#{silent.one? ? "target" : "targets"} #{silent.map { |declaration| "'#{declaration}'" }.join(", ")} " \
              "#{silent.one? ? "declares" : "declare"} no `run:` — nothing executes #{silent.one? ? "it" : "them"}; " \
              "declare `run: <command>` under the target to run one"
        end

        # The narrowing a host does for free: of the runnable candidates,
        # those whose placement executes here — the editor's macos target
        # on the Mac, its linux64 one on the box — so a name spanning both
        # resolves without being spelled. Not when a host was forced (the
        # placement has no say there), and not when it would leave nothing
        # (the one-value rule then refuses, or #assert_executable! says
        # why the one cannot run here).
        #
        # @param runnable [Array<Lifecycle::Target>]
        # @param forced [Boolean] whether `--runner` or `--container` named the host
        # @return [Array<Lifecycle::Target>]
        sig { params(runnable: T::Array[Lifecycle::Target], forced: T::Boolean).returns(T::Array[Lifecycle::Target]) }
        def executable_among(runnable, forced:)
          return runnable if forced

          here = runnable.select { |target| @dispatcher.bound?(target) && @dispatcher.executes?(target) }
          here.empty? ? runnable : here
        end

        # The stage as it is, for `--no-build`: refused when there is none,
        # since nothing here is going to make it.
        #
        # @param target [Lifecycle::Target]
        # @return [Pathname]
        # @raise [NotBuiltError]
        sig { params(target: Lifecycle::Target).returns(Pathname) }
        def stage!(target)
          stage = @store.stage_dir(target)
          return stage if stage.directory?

          raise NotBuiltError,
            "`#{target}` has no stage at #{stage}: `#{NO_BUILD_FLAG}` given and nothing built it — " \
              "`dev run #{target}` without the flag builds first, or `dev build #{target}`"
        end

        # Refuse a target whose placement cannot execute its platform,
        # naming the channel that ships it to a host that can.
        #
        # @param target [Lifecycle::Target]
        # @return [void]
        # @raise [NoExecutingHostError]
        # @raise [TargetDispatcher::UnboundTargetError]
        sig { params(target: Lifecycle::Target).void }
        def assert_executable!(target)
          return if @dispatcher.executes?(target)

          raise NoExecutingHostError,
            "no host here can execute #{target.platform}: `#{target}` is placed on #{@dispatcher.placement_for(target).name}, " \
              "which is not a #{target.platform} environment#{shipping_clause(target)}"
        end

        # The listing's caveat on a target `run` cannot execute here.
        #
        # @param target [Lifecycle::Target]
        # @return [String, nil]
        sig { params(target: Lifecycle::Target).returns(T.nilable(String)) }
        def executability_note(target)
          return nil if @dispatcher.executes?(target)

          "(no #{target.platform} host here#{shipping_clause(target)})"
        end

        # `; deploy <channel> ships it to one that can` for the first
        # channel accepting the target; empty when none does.
        #
        # @param target [Lifecycle::Target]
        # @return [String]
        sig { params(target: Lifecycle::Target).returns(String) }
        def shipping_clause(target)
          channel = @channels.find { |candidate| candidate.accepts?(target) }
          return "" if channel.nil?

          "; `dev deploy #{channel}` ships it to one that can"
        end
      end
    end
  end
end
