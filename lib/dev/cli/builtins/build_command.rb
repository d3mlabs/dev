# typed: strict
# frozen_string_literal: true

require "pathname"
require "stringio"
require "dev/cli/lifecycle_executor"
require "dev/cli/lock_installer"
require "dev/cli/parsed_args"
require "dev/cli/target_demand"
require "dev/cli/target_dispatcher"
require "dev/cli/target_listing"
require "dev/cli/target_selector"
require "dev/cli/command"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
require "dev/deps/selection"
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
      # here; the seam makes the target (#make): installs what its
      # dependency closure demands of the lock, builds each target it
      # `depends_on:` first — as this verb, so each dispatches where its
      # own placement says — then runs the builder, writing the stage into
      # the store's directory for the target (`DEV_STAGE`); `after` reports
      # it, and any deprecation the builder has to tell. A declaration with
      # no `builder:` has the checkout's tracked files as its stage (the
      # identity builder), so every target builds; one with no edges and
      # no `deps:` installs nothing before it.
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
        # @param demand [TargetDemand] what a target asks of the lock, and its edges
        # @param lock_installer [LockInstaller] the install of that ask
        # @param executor [LifecycleExecutor] runs this verb for each dependency
        # @param out [IO, StringIO]
        sig do
          params(
            selector: TargetSelector,
            dispatcher: TargetDispatcher,
            listing: TargetListing,
            ports: Lifecycle::Ports,
            store: Lifecycle::Store,
            demand: TargetDemand,
            lock_installer: LockInstaller,
            executor: LifecycleExecutor,
            out: T.any(IO, StringIO),
          ).void
        end
        def initialize(selector:, dispatcher:, listing:, ports:, store:, demand:, lock_installer:, executor: LifecycleExecutor.new, out: $stdout)
          super()
          @selector = selector
          @dispatcher = dispatcher
          @listing = listing
          @ports = ports
          @store = store
          @demand = demand
          @lock_installer = lock_installer
          @executor = executor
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
          make(env.target, env.stage, env.builder, context:)
        end

        sig { override.params(env: BuildEnv, context: ExecutionContext).void }
        def after(env, context:)
          _ = context
          @out.puts "built #{env.target} → #{env.stage}"
          env.builder.deprecations.each { |line| @out.puts line }
        end

        # Make a target's stage where this process runs: install what the
        # target demands of the lock, build each target it `depends_on:`
        # first — `build <dependency>` as itself, in `depends_on:` order,
        # each dispatching by its own placement and making its own edges
        # in turn — then run the builder. The verbs acting on a stage
        # (`run`, `package`) make it through here, so what "build" means
        # is said once.
        #
        # The install is the target's own closure, which already reaches
        # along the edges (a dependency's `deps:` and `exports:`), so a
        # dependency built here installs again what is already installed:
        # the install is idempotent, and a dependency placed elsewhere
        # installs its own closure there. A dependency reached twice (a
        # diamond) builds twice; the builder is the make-like rule, where
        # one exists.
        #
        # @param target [Lifecycle::Target]
        # @param stage [Pathname] the store's stage directory for the target
        # @param builder [Lifecycle::Builder] the declaration's builder
        # @param context [ExecutionContext]
        # @return [void]
        sig { params(target: Lifecycle::Target, stage: Pathname, builder: Lifecycle::Builder, context: ExecutionContext).void }
        def make(target, stage, builder, context:)
          selection = Dev::Deps::Selection.new(targets: [target.name], demand: @demand.demand_of(target))
          @lock_installer.install(project: context.project!, selection:, ui: context.ui)
          @demand.edges(target).each do |dependency|
            name = dependency.name
            @executor.execute(self, args: Cli::ParsedArgs.new(words: [name], positionals: [name]), context:)
          end
          builder.build(target, stage)
        end
      end
    end
  end
end
