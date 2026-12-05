# typed: strict
# frozen_string_literal: true

require "pathname"
require "stringio"
require "dev/cli/target_dispatcher"
require "dev/cli/target_listing"
require "dev/cli/target_selector"
require "dev/cli/command"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
require "dev/lifecycle"

module Dev
  module Cli
    module Builtins
      # `dev build [<target>]`: make one target's stage through its
      # declaration's builder. The verb exists iff the project declares
      # `targets:`, and acts on one target: the positional (a name or a
      # pattern, an omitted axis taking the declaration's first), or —
      # bare — the first declaration's default target, which is why a
      # project lists its fast-loop declaration first (the selector spells
      # the positional).
      #
      # The stage: `before` consumes the argv into the target
      # (TargetSelector), resolves where it runs (TargetDispatcher — the
      # declaration's `environment:` under the host rule, the runner
      # `--runner` names, or the container `--container` forces) and hands
      # that dispatch the verb's invocation (`build <target>`, fully
      # qualified, for a remote host) and the env for a seam that runs
      # here; the seam is the builder, writing the stage into the store's
      # directory for the target (`DEV_STAGE`); `after` reports it, and any
      # deprecation the builder has to tell. A declaration with no
      # `builder:` has the checkout's tracked files as its stage (the
      # identity builder), so every target builds.
      class BuildCommand < LifecycleCommand
        extend T::Sig

        NAME = "build"

        # What `before` resolves and the seam and `after` read.
        class BuildEnv < T::Struct
          const :target, Lifecycle::Target
          const :stage, Pathname
          const :builder, Lifecycle::Builder
        end

        Env = type_member { { fixed: BuildEnv } }

        # @param selector [TargetSelector] argv → the target
        # @param dispatcher [TargetDispatcher] the target → where it runs
        # @param listing [TargetListing] what the usage and completion list
        # @param ports [Lifecycle::Ports] the declarations' builders
        # @param store [Lifecycle::Store] where the stage goes
        # @param out [IO, StringIO]
        sig do
          params(
            selector: TargetSelector,
            dispatcher: TargetDispatcher,
            listing: TargetListing,
            ports: Lifecycle::Ports,
            store: Lifecycle::Store,
            out: T.any(IO, StringIO),
          ).void
        end
        def initialize(selector:, dispatcher:, listing:, ports:, store:, out: $stdout)
          super()
          @selector = selector
          @dispatcher = dispatcher
          @listing = listing
          @ports = ports
          @store = store
          @out = out
        end

        sig { override.returns(String) }
        def desc
          "Build a target's stage"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [@selector.positional]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          TargetSelector::FLAGS + DispatchResolver::FLAGS
        end

        sig { override.returns(T.nilable(Listing)) }
        def listing
          @listing.listing
        end

        sig { override.params(words: T::Array[String]).returns(T::Array[String]) }
        def completions(words)
          _ = words
          @listing.completions
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).returns(Dispatch::Outcome[BuildEnv]) }
        def before(args:, context:)
          _ = context
          target = @selector.select(args)
          dispatch = @dispatcher.dispatch_for(
            target, runner: args.value(DispatchResolver::RUNNER_FLAG), container: args.flag?(DispatchResolver::CONTAINER_FLAG),
          )
          dispatch.dispatch(Lifecycle::VerbInvocation.new(words: [NAME, target.name])) do
            BuildEnv.new(target:, stage: @store.stage_dir(target), builder: @ports.builder_for(target.declaration))
          end
        end

        sig { override.params(env: BuildEnv, context: ExecutionContext).void }
        def seam(env, context:)
          _ = context
          env.builder.build(env.target, env.stage)
        end

        sig { override.params(env: BuildEnv, context: ExecutionContext).void }
        def after(env, context:)
          _ = context
          @out.puts "built #{env.target} → #{env.stage}"
          env.builder.deprecations.each { |line| @out.puts line }
        end
      end
    end
  end
end
