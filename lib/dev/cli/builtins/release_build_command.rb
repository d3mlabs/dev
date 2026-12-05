# typed: strict
# frozen_string_literal: true

require "dev/cli/target_selector"
require "dev/cli/command"
require "dev/cli/dispatch"
require "dev/cli/dispatch_resolver"
require "dev/lifecycle"
require "dev/cli/lifecycle_executor"
require_relative "package_command"

module Dev
  module Cli
    module Builtins
      # `dev release <version> <target>`: one build of a release, at its tag
      # — the unit `dev release <version>` runs per release target, and the
      # repair step inside an unfinished cut: an operator releases the one
      # build whose host failed from another (`--runner <label>`, or
      # natively), then runs the cut again, which finds it on and finishes.
      # The unit never creates the release and never publishes it; a
      # published release is never revised, the next version follows it.
      # The verb follows the data: it dispatches by the build's placement
      # exactly as `package` does (on this machine, in the container, on a
      # runner), and on that host it implies `package` the way `package`
      # implies `build` — make-like, so a build whose artifact is current
      # at the tag is not rebuilt — then puts the artifact on the release from there
      # (Lifecycle::ReleaseUpload: the assets gathered in that host's
      # `.releases/<tag>/`, uploaded, the build's fact recorded). Nothing
      # crosses back but the fact; a unit whose fact already names its
      # artifact uploads nothing.
      #
      # The stage: `before` reads the version into the tag and the build by
      # its name — a build `release.targets` names, or the verb is not for
      # it — and resolves the dispatch; on the host that runs it, the
      # refusals a release's rules demand come before any build: a dirty
      # tree, a `VERSION` that is not the tag's, a tag with no release on
      # the forge (`dev release <version>` creates it — a unit never does,
      # since the release needs the pushed tag and the identity that made
      # it). The seam is `package <target>` run as itself through the
      # executor; `after` reads the artifact from the store and uploads.
      # The git half of a release — the bump, the tag, the push, the
      # draft, the publish — is none of this verb's: ReleaseCommand's, in
      # the checkout the release was typed in.
      class ReleaseBuildCommand < LifecycleCommand
        extend T::Sig

        # The unit takes exactly a version and a target.
        class ArgumentsError < ArgumentError; end

        # A target the release does not contain: `release.targets` is what a
        # release carries, and a unit cannot add to it.
        class NotAReleaseTargetError < ArgumentError; end

        # `package` ran and left no artifact in the store — a wiring bug.
        class NotPackagedError < StandardError; end

        NAME = "release"

        # What `before` resolves.
        class UnitEnv < T::Struct
          const :tag, Lifecycle::ReleaseTag
          const :target, Lifecycle::Target
        end

        Env = type_member { { fixed: UnitEnv } }

        # @param release [Lifecycle::ReleaseTargets] what the release contains
        # @param selector [TargetSelector] the build grammar
        # @param dispatcher [TargetDispatcher] where a build runs
        # @param package [PackageCommand] the verb run on the host, as itself
        # @param store [Lifecycle::Store] where `package` leaves the artifact
        # @param upload [Lifecycle::ReleaseUpload] the artifact onto the release
        # @param executor [LifecycleExecutor] runs `package`
        # @param out [IO, StringIO] where the unit's line prints
        sig do
          params(
            release: Lifecycle::ReleaseTargets,
            selector: TargetSelector,
            dispatcher: TargetDispatcher,
            package: PackageCommand,
            store: Lifecycle::Store,
            upload: Lifecycle::ReleaseUpload,
            executor: LifecycleExecutor,
            out: T.any(IO, StringIO),
          ).void
        end
        def initialize(release:, selector:, dispatcher:, package:, store:, upload:, executor: LifecycleExecutor.new, out: $stdout)
          super()
          @release = release
          @selector = selector
          @dispatcher = dispatcher
          @package = package
          @store = store
          @upload = upload
          @executor = executor
          @out = out
        end

        sig { override.returns(String) }
        def desc
          "Release one target at its tag: package it where it is placed and put it on the GitHub release from there\n" \
            "What `dev release <version>` runs per release target; the release must exist (the cut creates it)."
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<version> <target>"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new("version", desc: "the version released, whose tag the tree must be at"),
            Cli::Positional.new("target", desc: "one of the release's targets"),
          ]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          DispatchResolver::FLAGS
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).returns(Dispatch::Outcome[UnitEnv]) }
        def before(args:, context:)
          tag, target = select(args)
          dispatch = @dispatcher.dispatch_for(
            target, runner: args.value(DispatchResolver::RUNNER_FLAG), container: args.flag?(DispatchResolver::CONTAINER_FLAG),
          )
          dispatch.dispatch(Lifecycle::VerbInvocation.new(words: [NAME, tag.version, target.name])) do
            root = context.project!.root
            # Refused here, before the builder runs: a build of what is not
            # the release's would be a build for nothing.
            @upload.assert_releasable!(tag, state: Lifecycle::GitState.read(root), version: Lifecycle::ProjectVersion.declared(root))
            UnitEnv.new(tag:, target:)
          end
        end

        # `package <target>` as itself: the make-like rule decides whether
        # the builder runs; the artifact lands in this host's store.
        sig { override.params(env: UnitEnv, context: ExecutionContext).void }
        def seam(env, context:)
          name = env.target.name
          @executor.execute(@package, args: Cli::ParsedArgs.new(words: [name], positionals: [name]), context:)
        end

        sig { override.params(env: UnitEnv, context: ExecutionContext).void }
        def after(env, context:)
          _ = context
          artifact = @store.artifact(env.target)
          raise NotPackagedError, "#{env.target}: `package` left no artifact in the store at #{@store.dir(env.target)}" if artifact.nil?

          uploaded = @upload.upload(artifact, tag: env.tag)
          @out.puts(
            if uploaded.already then "#{uploaded.entry.name} already on #{env.tag}'s release (#{uploaded.entry.build_id})"
            else "released #{uploaded.entry.name} → #{env.tag}'s release (#{uploaded.entry.build_id})"
            end,
          )
        end

        private

        # The version and the target the two words name.
        #
        # @param args [Cli::ParsedArgs]
        # @return [Array(Lifecycle::ReleaseTag, Lifecycle::Target)]
        # @raise [ArgumentsError]
        # @raise [NotAReleaseTargetError]
        # @raise [Lifecycle::ReleaseTag::InvalidVersionError]
        sig { params(args: Cli::ParsedArgs).returns([Lifecycle::ReleaseTag, Lifecycle::Target]) }
        def select(args)
          version, name = args.positionals
          if version.nil? || name.nil? || args.positionals.size > 2
            raise ArgumentsError, "`dev release <version> <target>` takes a version and one target, got #{args.positionals.map(&:inspect).join(", ")}"
          end

          tag = Lifecycle::ReleaseTag.new(version)
          target = @selector.select(Cli::ParsedArgs.new(words: [name], positionals: [name])) { |candidates| released!(candidates, name) }
          [tag, target]
        end

        # The candidates the unit can act on: the release's. None is the
        # refusal: `release.targets` is what a release carries, and a unit
        # cannot add to it.
        #
        # @param candidates [Array<Lifecycle::Target>] what the name admits
        # @param name [String] as written, for the message
        # @return [Array<Lifecycle::Target>]
        # @raise [NotAReleaseTargetError]
        sig { params(candidates: T::Array[Lifecycle::Target], name: String).returns(T::Array[Lifecycle::Target]) }
        def released!(candidates, name)
          released = candidates.select { |target| @release.targets.include?(target) }
          return released unless released.empty?

          raise NotAReleaseTargetError,
            "#{name} is not a release target (release.targets: #{@release.targets.map(&:name).join(", ")}) — a release carries what it declares"
        end
      end
    end
  end
end
