# typed: strict
# frozen_string_literal: true

require "digest"
require "pathname"
require "stringio"
require "time"
require "dev/cli/builtins/build_command"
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
      # `dev package [<target>] [--no-build]`: turn one target into its
      # artifact in the store — the archive its declaration's packager
      # makes of the stage, stamped with `build-id.json`. `package` implies
      # `build`, make-like: the target is made first (BuildCommand#make —
      # the install of what its closure demands, its dependencies, then
      # its builder) unless the store's artifact for the target is current
      # — packaged from a clean tree at the commit the tree is at now
      # (Manifest::Artifact#current?) — or `--no-build` says to trust the
      # stage as it is, in which case nothing of `build` runs; a
      # declaration with no `builder:` stages the checkout's tracked files
      # (the identity builder). A declaration with `packager: none` is built, never
      # packaged, and is refused here by name.
      #
      # The stage: `before` consumes the argv into the target, resolves the
      # dispatch (the declaration's `environment:` under the host rule, the runner
      # `--runner` names, or the container `--container` forces) and hands it the invocation a remote host
      # would run (`package <target> [--no-build]`, with the artifact to
      # bring back under `--fetch`) and, for a seam that runs here, the env
      # — reading the tree's state once (the same reading decides staleness
      # and is what the stamp records); the seam is the make when needed,
      # then the packager, writing `<target>.<ext>` beside the stage;
      # `after` hashes the archive, derives the build id and stamps the
      # manifest — last, so a directory without one reads as unpackaged —
      # reports the artifact with any deprecation the ports that ran have
      # to tell, and names it to the enclosing Actions step when there is
      # one, which is how the generic workflow knows what `--fetch`
      # uploads. A dispatch that carried the verb out with `--fetch` lands
      # the artifact in this machine's store instead, and `before` names
      # that one to the step the same way — a runner's dev packaging in its
      # container is the case: the container's dev stamps, the job's dev
      # reports. The packed archive crosses from the seam to `after`
      # through the env: the template's one channel between the stages.
      #
      # Before the archive is written, the packager presents the tree as
      # it will ship to every channel whose `targets:` names the target
      # (Lifecycle::Acceptance): a destination that installs the tree by
      # rules of its own refuses an incomplete one here, where the
      # producer can fix it, rather than on the host installing it after
      # the release is immutable. The verb asks every publisher the same
      # way and knows no channel by name.
      class PackageCommand < LifecycleCommand
        extend T::Sig

        NAME = "package"
        NO_BUILD_FLAG = "--no-build"
        FETCH_FLAG = "--fetch"

        # `package` reached a target that declares `packager: none`.
        class NotPackageableError < ArgumentError; end

        # `after` ran before the seam left an archive — a wiring bug.
        class NothingPackedError < StandardError; end

        # `--fetch` returned and this machine's store holds no stamped
        # artifact of the build: the dispatch reported success and landed
        # nothing where `dev deploy` here would read it.
        class ArtifactNotFetchedError < RuntimeError; end

        # What `before` resolves; the seam fills `packed` for `after`.
        class PackageEnv
          extend T::Sig

          sig { returns(Lifecycle::Target) }
          attr_reader :target

          sig { returns(Pathname) }
          attr_reader :stage

          # @return [Pathname] the archive path without its extension
          sig { returns(Pathname) }
          attr_reader :archive_stem

          sig { returns(Lifecycle::Builder) }
          attr_reader :builder

          sig { returns(Lifecycle::Packager) }
          attr_reader :packager

          # @return [Lifecycle::Acceptance] the channels receiving the target, shown the tree before it is archived
          sig { returns(Lifecycle::Acceptance) }
          attr_reader :acceptance

          # @return [Lifecycle::GitState] the tree as read in `before`
          sig { returns(Lifecycle::GitState) }
          attr_reader :state

          # @return [String, nil] why the builder does not run; nil when it does
          sig { returns(T.nilable(String)) }
          attr_reader :build_skipped

          # @return [Lifecycle::PackedArchive, nil] what the seam wrote
          sig { returns(T.nilable(Lifecycle::PackedArchive)) }
          attr_accessor :packed

          sig do
            params(
              target: Lifecycle::Target,
              stage: Pathname,
              archive_stem: Pathname,
              builder: Lifecycle::Builder,
              packager: Lifecycle::Packager,
              acceptance: Lifecycle::Acceptance,
              state: Lifecycle::GitState,
              build_skipped: T.nilable(String),
            ).void
          end
          def initialize(target:, stage:, archive_stem:, builder:, packager:, acceptance:, state:, build_skipped:)
            @target = target
            @stage = stage
            @archive_stem = archive_stem
            @builder = builder
            @packager = packager
            @acceptance = acceptance
            @state = state
            @build_skipped = build_skipped
            @packed = T.let(nil, T.nilable(Lifecycle::PackedArchive))
          end

          # @return [Lifecycle::PackedArchive]
          # @raise [NothingPackedError]
          sig { returns(Lifecycle::PackedArchive) }
          def packed!
            @packed || raise(NothingPackedError, "package: `after` ran before the seam packed #{@target}")
          end
        end

        Env = type_member { { fixed: PackageEnv } }

        # @param selector [TargetSelector] argv → the target
        # @param dispatcher [TargetDispatcher] the target → where it runs
        # @param listing [TargetListing] what the usage and completion list
        # @param ports [Lifecycle::Ports] the declarations' builders and packagers, the channels' publishers
        # @param store [Lifecycle::Store] where the artifact goes
        # @param build [BuildCommand] what makes the stage before the packager
        # @param channels [Array<Lifecycle::Channel>] the project's channels
        #   with a protocol; the ones accepting a target are shown its tree
        # @param clock [Proc] the packaging instant (injectable for tests)
        # @param step_outputs [Lifecycle::StepOutputs] the enclosing Actions step's, or none
        # @param out [IO, StringIO]
        sig do
          params(
            selector: TargetSelector,
            dispatcher: TargetDispatcher,
            listing: TargetListing,
            ports: Lifecycle::Ports,
            store: Lifecycle::Store,
            build: BuildCommand,
            channels: T::Array[Lifecycle::Channel],
            clock: T.proc.returns(Time),
            step_outputs: Lifecycle::StepOutputs,
            out: T.any(IO, StringIO),
          ).void
        end
        def initialize(
          selector:, dispatcher:, listing:, ports:, store:, build:, channels: [],
          clock: -> { Time.now }, step_outputs: Lifecycle::StepOutputs.from_env, out: $stdout
        )
          super()
          @selector = selector
          @dispatcher = dispatcher
          @listing = listing
          @ports = ports
          @store = store
          @build = build
          @channels = channels
          @clock = clock
          @step_outputs = step_outputs
          @out = out
        end

        sig { override.returns(String) }
        def desc
          "Package a target into its artifact\n" \
            "Builds first unless the artifact is current with the tree; the archive and build-id.json land in the store " \
            "of the host that packaged (--fetch brings them back from a remote one)."
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [@selector.positional]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          TargetSelector::FLAGS + [Cli::Flag.new(NO_BUILD_FLAG, desc: "package the stage as it is, without building first")] +
            DispatchResolver::FLAGS +
            [Cli::Flag.new(FETCH_FLAG, desc: "after a remote package, download the artifact into this machine's store")]
        end

        sig { override.returns(T.nilable(Listing)) }
        def listing
          @listing.listing(targets: packageable_targets)
        end

        sig { override.params(words: T::Array[String]).returns(T::Array[String]) }
        def completions(words)
          _ = words
          @listing.completions(targets: packageable_targets)
        end

        # A `--fetch` the dispatch carried out leaves the artifact in this
        # machine's store, where a package here would have stamped it; the
        # verb reads it back from there and names it to the enclosing step
        # as `after` names one stamped here. The one place a verb reads the
        # outcome: a fetch is the dispatch handing something back to this
        # process, and what to do with it is the verb's.
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).returns(Dispatch::Outcome[PackageEnv]) }
        def before(args:, context:)
          target = @selector.select(args) { |candidates| packageable!(candidates) }
          no_build = args.flag?(NO_BUILD_FLAG)
          fetch = args.flag?(FETCH_FLAG)
          dispatch = @dispatcher.dispatch_for(
            target, runner: args.value(DispatchResolver::RUNNER_FLAG), container: args.flag?(DispatchResolver::CONTAINER_FLAG),
          )
          outcome = dispatch.dispatch(invocation(target, no_build:, fetch:)) do
            state = Lifecycle::GitState.read(context.project!.root)
            PackageEnv.new(
              target:,
              stage: @store.stage_dir(target),
              archive_stem: @store.archive_stem(target),
              builder: @ports.builder_for(target.declaration),
              packager: @ports.packager_for(target.declaration),
              acceptance: acceptance_for(target),
              state:,
              build_skipped: build_skipped(target, state, no_build:),
            )
          end
          case outcome
          when Dispatch::Outcome::Done
            name_to_step(fetched!(target)) if fetch
          when Dispatch::Outcome::Run
            nil
          else
            T.absurd(outcome)
          end
          outcome
        end

        sig { override.params(env: PackageEnv, context: ExecutionContext).void }
        def seam(env, context:)
          @build.make(env.target, env.stage, env.builder, context:) if env.build_skipped.nil?
          env.packed = env.packager.package(env.target, env.stage, env.archive_stem, acceptance: env.acceptance)
        end

        # The build id's semver is read from the tree now, not at wiring:
        # `release` bumps `VERSION` and then packages, and the artifacts of
        # the cut must carry the version they are released under.
        sig { override.params(env: PackageEnv, context: ExecutionContext).void }
        def after(env, context:)
          packed = env.packed!
          now = @clock.call
          semver = Lifecycle::ProjectVersion.read(context.project!.root)
          artifact = @store.stamp(
            Lifecycle::Manifest::Artifact.new(
              stamp: Lifecycle::Manifest::Stamp.now(now:),
              target: env.target,
              state: env.state,
              packaged_at: now,
              builder: env.builder.name,
              builder_version: env.builder.version,
              build_id: Lifecycle::BuildId.derive(state: env.state, semver:, now:),
              archive: packed.name,
              archive_sha256: Digest::SHA256.file(packed.archive.to_s).hexdigest,
            ),
          )
          @out.puts "build skipped: #{env.build_skipped}" if env.build_skipped
          @out.puts "packaged #{artifact.name} → #{artifact.archive} (#{artifact.manifest.build_id})"
          deprecations(env).each { |line| @out.puts line }
          name_to_step(artifact)
        end

        private

        # Name an artifact this machine's store holds to the enclosing
        # Actions step, when there is one: what the generic workflow uploads
        # for `--fetch`.
        #
        # @param artifact [Lifecycle::Artifact]
        # @return [void]
        sig { params(artifact: Lifecycle::Artifact).void }
        def name_to_step(artifact)
          @step_outputs.artifact(artifact.name, files: artifact.files)
        end

        # The artifact `--fetch` landed in this machine's store.
        #
        # @param target [Lifecycle::Target]
        # @return [Lifecycle::Artifact]
        # @raise [ArtifactNotFetchedError] when the store holds none
        sig { params(target: Lifecycle::Target).returns(Lifecycle::Artifact) }
        def fetched!(target)
          @store.artifact(target) || raise(
            ArtifactNotFetchedError,
            "#{FETCH_FLAG} brought no artifact of #{target} into #{@store.dir(target)}: " \
              "the dispatch succeeded and left nothing there; see its output for what it packaged and where",
          )
        end

        # What the ports that ran have to tell: the builder's only when it
        # ran (a skipped builder read nothing), the packager's always.
        #
        # @param env [PackageEnv]
        # @return [Array<String>]
        sig { params(env: PackageEnv).returns(T::Array[String]) }
        def deprecations(env)
          (env.build_skipped.nil? ? env.builder.deprecations : []) + env.packager.deprecations
        end

        # The verb as a remote host runs it: the target fully qualified and
        # the verb's own flags kept — `--fetch` among them, so every dev in
        # the chain brings the artifact one hop toward the operator (a
        # runner's into its store for the job's upload, a host's out of its
        # container; the last, native one has nowhere to bring it from and
        # ignores it) — and, beside the words, where the artifact lands
        # here: the store directory the target has on this machine.
        #
        # @param target [Lifecycle::Target]
        # @param no_build [Boolean]
        # @param fetch [Boolean]
        # @return [Lifecycle::VerbInvocation]
        sig { params(target: Lifecycle::Target, no_build: T::Boolean, fetch: T::Boolean).returns(Lifecycle::VerbInvocation) }
        def invocation(target, no_build:, fetch:)
          words = [NAME, target.name]
          words << NO_BUILD_FLAG if no_build
          words << FETCH_FLAG if fetch
          Lifecycle::VerbInvocation.new(
            words:, fetch: fetch ? Lifecycle::ArtifactFetch.new(name: target.name, into: @store.dir(target)) : nil,
          )
        end

        # @return [Array<Lifecycle::TargetDeclaration>] the targets `package` acts on
        sig { returns(T::Array[Lifecycle::TargetDeclaration]) }
        def packageable_targets
          @selector.declarations.select(&:packageable?)
        end

        # The destinations shown the target's tree before it is archived:
        # every channel whose accept set holds the target, with its
        # publisher, in channel order.
        #
        # @param target [Lifecycle::Target]
        # @return [Lifecycle::Acceptance]
        # @raise [Lifecycle::Ports::UnknownPublisherError]
        sig { params(target: Lifecycle::Target).returns(Lifecycle::Acceptance) }
        def acceptance_for(target)
          receiving = @channels.select { |channel| channel.accepts?(target) }
          Lifecycle::Acceptance.new(acceptors: receiving.to_h { |channel| [channel, @ports.publisher_for(channel)] })
        end

        # The candidates `package` can act on: those of a packageable
        # declaration. None at all is the refusal, naming what was asked.
        #
        # @param candidates [Array<Lifecycle::Target>] what the name admits
        # @return [Array<Lifecycle::Target>]
        # @raise [NotPackageableError]
        sig { params(candidates: T::Array[Lifecycle::Target]).returns(T::Array[Lifecycle::Target]) }
        def packageable!(candidates)
          packageable = candidates.select { |target| target.declaration.packageable? }
          return packageable unless packageable.empty?

          unshipped = candidates.map(&:declaration).uniq
          raise NotPackageableError,
            "#{unshipped.one? ? "target" : "targets"} #{unshipped.map { |declaration| "'#{declaration}'" }.join(", ")} " \
              "#{unshipped.one? ? "declares" : "declare"} `packager: none` — built, never packaged; " \
              "`dev build #{unshipped.first}` builds it"
        end

        # Why the builder does not run before the packager, or nil when it
        # does: `--no-build`, or an artifact current with the tree (the
        # manifest carries this commit and the tree it was packaged from
        # was clean).
        #
        # @param target [Lifecycle::Target]
        # @param state [Lifecycle::GitState] the tree now
        # @param no_build [Boolean] the flag
        # @return [String, nil]
        sig { params(target: Lifecycle::Target, state: Lifecycle::GitState, no_build: T::Boolean).returns(T.nilable(String)) }
        def build_skipped(target, state, no_build:)
          return "#{NO_BUILD_FLAG} given" if no_build

          artifact = @store.artifact(target)
          return nil if artifact.nil? || !artifact.current?(state)

          "the artifact is current (#{artifact.manifest.build_id})"
        end
      end
    end
  end
end
