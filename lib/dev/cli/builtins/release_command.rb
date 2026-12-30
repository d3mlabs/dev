# typed: strict
# frozen_string_literal: true

require "pathname"
require "uri"
require "dev/cli/target_listing"
require "dev/cli/command"
require "dev/cli/dispatch"
require "dev/lifecycle"
require "dev/cli/lifecycle_executor"
require "dev/cli/dispatch_resolver"
require_relative "release_build_command"

module Dev
  module Cli
    module Builtins
      # `dev release [<version>|major|minor|patch]`: cut a release and
      # stop; no word is the patch bump of the version in source. The cut
      # is a clean tree, a bump
      # commit when the project keeps its version in source, the tag, the
      # push — resumable, so a retry whose cut already landed (HEAD tagged)
      # finishes the release instead of cutting a second one, the bare
      # retry included: the version in source is the cut's, and its tag
      # on HEAD says so before any bump is computed — and the
      # GitHub release as a draft. Then each release build
      # (`release.targets`, or every build of every packageable target
      # under `release: {}`) is **released at the tag** — `dev release
      # <version> <target>` run as itself per build (ReleaseBuildCommand),
      # so each dispatches by its own environment and the make-like rule
      # applies (a bump commit makes every earlier artifact stale by
      # construction, which is why the cut comes first) — the archive
      # landing on the draft as `<target>-<version>.<ext>` from the host
      # that packaged it, with the build's fact beside it. **Nothing is
      # deployed**: distribution is `deploy <channel> --release <version>`
      # per channel, a week later from the same bytes if need be.
      #
      # The verb follows the data: a stage runs where its input is, and
      # only the outcome crosses back. The git state — bump, tag, push, the
      # draft, the publish — is this checkout's and stays here, and this
      # command is always native for it; the unit is one build's and runs
      # wherever that build's placement sends it, and what comes back is
      # the fact that its assets are on the draft, never the bytes. So a
      # release whose build is host-placed elsewhere, or runner-only, cuts
      # from here all the same, and this machine's store is no waypoint.
      # The split is `deploy`'s: one command heads the fan-out, another is
      # the unit, and neither asks which it is. Two words after the verb —
      # `dev release 1.2.0 cellbound-3d-linux64-release` — reach the unit
      # directly; this command only routes them to it.
      #
      # The stage: `before` resolves the version (given, or the next of the
      # one in source — ProjectVersion.next) into the tag and reads the
      # checkout into the cut's plan (ReleaseCut#plan — clean, on a branch,
      # the tag absent or already on HEAD, the bump if any, the base and
      # its drift), shows the plan in a frame — the **base line** first:
      # which branch and commit is being released, how far from the
      # previous tag, and whether the checkout is behind or ahead of
      # origin as last fetched, since the cut never pulls — and asks
      # `Proceed?` unless `--yes`; with no terminal to ask at it refuses,
      # never proceeds silently or hangs. The verb orchestrates
      # from wherever it was invoked, so its own dispatch is native
      # and each unit resolves its own. The seam is the cut, the push and
      # the draft, one step each under a `Cutting` frame, then the unit per
      # release build in its own step — the project's builders and
      # packagers run inside it, so a failure there leaves the tag pushed
      # and the draft for the retry to resume. A retry finds the release
      # and reads each build's fact before dispatching anything: a build
      # already on at the tag's commit is noted and its unit not run — so
      # a build an operator released onto another host by hand
      # (`dev release <version> <target> --runner <label>`, the placed host
      # being down) is not sent back to the host that failed. This command
      # keeps no state: what is done is read from the forge, the source a
      # first run reads.
      # `after`, under a `Publishing` frame, reads every build's fact back
      # (ReleaseFacts) and checks each is on, its asset among the
      # release's, its build id from a clean tree at the tag's commit —
      # the same guarantee the local store check gave, enforced against
      # what the forge holds — composes `release.json` (Manifest::Release:
      # the tag, its commit, the archives in release order) and publishes
      # the draft; then the epilogue and the split's hint — nothing
      # deployed, `deploy <channel> --release` ships it. The release's
      # page crosses from the seam to `after` through the env: the
      # template's one channel between the stages.
      #
      # A release moves no head. On a project deploying through the gh
      # channel the forge's latest designation is that channel's head, so
      # the release is published with `--latest=false` and `deploy gh`
      # designates it. And a head is only safe on a release the forge has
      # frozen: the epilogue warns when the release came out mutable,
      # naming the repository setting that freezes the next one.
      class ReleaseCommand < LifecycleCommand
        extend T::Sig

        # `release` takes one word — a version or a bump — or none (or a
        # version and a build, the unit's); a bump needs a `VERSION` to bump
        # from.
        class VersionArgumentError < ArgumentError; end

        # `--runner` or `--container` on the cut: the dispatch flags are one
        # build's, the unit's.
        class DispatchFlagError < ArgumentError; end

        # A release build has no fact on the release, or its asset is not
        # among the release's, after its unit ran — the release did not
        # land.
        class NotReleasedError < RuntimeError; end

        # A release build's fact was not packaged from a clean tree at the
        # tag's commit — it was released from another tree, or the tree
        # moved under the cut.
        class ArtifactNotAtTagError < RuntimeError; end

        # `after` ran before the seam found or created the GitHub release —
        # a wiring bug.
        class ReleaseNotCreatedError < StandardError; end

        # The operator answered no at the confirm: nothing was cut.
        class DeclinedError < RuntimeError; end

        # No terminal to confirm at and no `--yes`: a release is never cut
        # on an assumed yes.
        class NoTerminalError < RuntimeError; end

        NAME = "release"
        LISTING_HEADING = "Release targets"
        YES_FLAG = "--yes"
        FLAGS = T.let(
          [Cli::Flag.new(YES_FLAG, desc: "skip the confirmation (required where there is no terminal to ask at)")].freeze,
          T::Array[Cli::Flag],
        )
        CONFIRM = "Proceed?"

        # What `before` resolves; the seam fills `release` for `after`.
        class ReleaseEnv
          extend T::Sig

          sig { returns(Lifecycle::ReleaseTag) }
          attr_reader :tag

          # @return [Lifecycle::ReleaseCut::Plan] what the cut will do
          sig { returns(Lifecycle::ReleaseCut::Plan) }
          attr_reader :plan

          # @return [Array<Lifecycle::Target>] the release targets, in order
          sig { returns(T::Array[Lifecycle::Target]) }
          attr_reader :targets

          # @return [Lifecycle::GithubReleases::Found, nil] the GitHub release the seam found or created
          sig { returns(T.nilable(Lifecycle::GithubReleases::Found)) }
          attr_accessor :release

          # @return [Hash{Lifecycle::Target => Lifecycle::Manifest::Release::Archive}]
          #   the builds the seam found already on the release at the tag's
          #   commit, with their entries: their units were not run
          sig { returns(T::Hash[Lifecycle::Target, Lifecycle::Manifest::Release::Archive]) }
          attr_accessor :done

          # @return [Boolean] whether the seam created the release this run
          #   — a release that carries nothing yet
          sig { returns(T::Boolean) }
          attr_accessor :created

          sig { params(tag: Lifecycle::ReleaseTag, plan: Lifecycle::ReleaseCut::Plan, targets: T::Array[Lifecycle::Target]).void }
          def initialize(tag:, plan:, targets:)
            @tag = tag
            @plan = plan
            @targets = targets
            @release = T.let(nil, T.nilable(Lifecycle::GithubReleases::Found))
            @done = T.let({}, T::Hash[Lifecycle::Target, Lifecycle::Manifest::Release::Archive])
            @created = T.let(false, T::Boolean)
          end

          # @return [Lifecycle::GithubReleases::Found]
          # @raise [ReleaseNotCreatedError]
          sig { returns(Lifecycle::GithubReleases::Found) }
          def release!
            @release || raise(ReleaseNotCreatedError, "release #{@tag}: `after` ran before the seam found or created the GitHub release")
          end
        end

        Env = type_member { { fixed: ReleaseEnv } }

        # @param release [Lifecycle::ReleaseTargets] what a release contains
        # @param cut [Lifecycle::ReleaseCut] the git half, over the checkout
        # @param unit [ReleaseBuildCommand] the verb run per release target
        # @param releases [Lifecycle::GithubReleases] the release archive on the forge
        # @param facts [Lifecycle::ReleaseFacts] the per-build facts each unit leaves on the release
        # @param listing [TargetListing] what the usage lists
        # @param designates_latest [Boolean] whether the forge may designate
        #   the release its latest; false on a project with a gh channel,
        #   whose head the designation is
        # @param executor [LifecycleExecutor] runs the unit as itself
        sig do
          params(
            release: Lifecycle::ReleaseTargets,
            cut: Lifecycle::ReleaseCut,
            unit: ReleaseBuildCommand,
            releases: Lifecycle::GithubReleases,
            facts: Lifecycle::ReleaseFacts,
            listing: TargetListing,
            designates_latest: T::Boolean,
            executor: LifecycleExecutor,
          ).void
        end
        def initialize(release:, cut:, unit:, releases:, facts:, listing:, designates_latest: true, executor: LifecycleExecutor.new)
          super()
          @release = release
          @cut = cut
          @unit = unit
          @releases = releases
          @facts = facts
          @listing = listing
          @designates_latest = designates_latest
          @executor = executor
        end

        sig { override.returns(String) }
        def desc
          "Cut a release: tag, release each target at the tag from the host that packages it, publish the GitHub release\n" \
            "Bumps VERSION when the project keeps one — the patch when no version is given; a retry resumes a cut that landed. " \
            "Deploys nothing. `release <version> <target>` releases one target onto an existing release."
        end

        # One word: a version, or the part of VERSION to bump; or the
        # unit's two.
        sig { override.returns(T.nilable(String)) }
        def synopsis
          "[<version>|major|minor|patch] | <version> <target>"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "version", optional: true,
              desc: "the version to cut, or the part of VERSION to bump — major, minor or patch (default: patch)",
            ),
            Cli::Positional.new("target", optional: true, desc: "with a version: release this one target onto that version's release"),
          ]
        end

        sig { override.returns(T.nilable(Listing)) }
        def listing
          @listing.listing_of(@release.targets, heading: LISTING_HEADING)
        end

        # The unit's dispatch flags ride through this command's parse; the
        # cut itself refuses them.
        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          FLAGS + DispatchResolver::FLAGS
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).returns(Dispatch::Outcome[ReleaseEnv]) }
        def before(args:, context:)
          # Two words name one build: the unit's, run as itself, nothing of
          # the cut's.
          if args.positionals.size == 2
            @executor.execute(@unit, args:, context:)
            return Dispatch::Outcome::Done[ReleaseEnv].new
          end
          DispatchResolver::FLAGS.each do |flag|
            next unless args.flag?(flag.name) || args.value(flag.name)

            raise DispatchFlagError, "#{flag.name} applies to one target — `dev release <version> <target> #{flag.name}`; the cut runs here"
          end

          tag = Lifecycle::ReleaseTag.new(version(args, root: context.project!.root))
          env = ReleaseEnv.new(tag:, plan: @cut.plan(tag), targets: @release.targets)
          show_plan(env, ui: context.ui)
          confirm!(args, ui: context.ui)
          # The verb orchestrates from here: the cut is this checkout's git,
          # and each `package` it runs resolves its own dispatch — so
          # the dispatch is native and the invocation it is handed is never
          # spoken to a host.
          Dispatch::Native.new.dispatch(Lifecycle::VerbInvocation.new(words: [NAME, tag.version])) { env }
        end

        sig { override.params(env: ReleaseEnv, context: ExecutionContext).void }
        def seam(env, context:)
          ui = context.ui
          plan = env.plan
          ui.frame(plan.resuming ? "Resuming #{plan.tag}" : "Cutting #{plan.tag}") do
            bump = plan.bump
            ui.spin("Bumping #{Lifecycle::ProjectVersion::FILE_NAME} #{bump.from} → #{bump.to}") { @cut.bump!(plan) } if bump
            ui.spin("Tagging #{plan.tag}") { @cut.tag!(plan) } unless plan.resuming
            ui.spin("Pushing #{plan.branch} + tag #{plan.tag} to #{Lifecycle::ReleaseCut::REMOTE}") { @cut.push!(plan) }
            # The draft precedes the units: each lands on it.
            env.release = find_or_create(env, ui:)
            env.done = already_released(env, ui:)
            # The unit spawns the builder with the terminal (its output,
            # its progress bars): a step, never a spin.
            env.targets.each do |target|
              entry = env.done[target]
              if entry
                ui.note("{{v}} #{target} already on #{plan.tag} (#{entry.build_id}) — not dispatched")
              else
                ui.step("Releasing #{target} onto #{plan.tag}") { release_build(target, tag: env.tag, context:) }
              end
            end
          end
        end

        sig { override.params(env: ReleaseEnv, context: ExecutionContext).void }
        def after(env, context:)
          ui = context.ui
          page = env.release!
          sha = @cut.sha(env.tag)
          finished = finished_release(env)
          manifest = finished || ui.frame("Publishing #{env.tag}") do
            entries = ui.spin("Reading each build's fact from #{env.tag}'s release") { released_entries(env, sha:) }
            completed = ui.spin("Writing #{Lifecycle::Manifest::Release::FILE_NAME}") { @facts.release(env.tag, sha:, archives: entries) }
            # Last, so the asset list a repository with immutable releases
            # freezes at publish is the complete one (dev#679).
            ui.spin("Publishing GitHub release #{env.tag}") { @releases.publish(env.tag, latest: @designates_latest) } if page.draft
            completed
          end
          report(env, sha, page.url, manifest, facts: @releases.facts(env.tag), finished: !finished.nil?, ui:)
        end

        private

        # The version to release: the one word given when it is a version;
        # the next of the version in source when it is a bump word, or when
        # nothing is given (the patch — a routine release) — unless the
        # version in source is already cut on HEAD, which is a retry of
        # that cut and resumes it.
        #
        # @param args [Cli::ParsedArgs]
        # @param root [Pathname] the project root, where `VERSION` is read
        # @return [String]
        # @raise [VersionArgumentError] more than one word; a bump with no `VERSION` to bump from
        # @raise [Lifecycle::ProjectVersion::NotSemverError] a bump of a version that is not three numbers
        sig { params(args: Cli::ParsedArgs, root: Pathname).returns(String) }
        def version(args, root:)
          words = args.positionals
          if words.length > 1
            raise VersionArgumentError,
              "release takes one version or bump (`dev release`, `dev release 1.2.0`, `dev release minor`), " \
                "or a version and one target (`dev release 1.2.0 <target>`), got #{words.map(&:inspect).join(", ")}"
          end

          word = words.first
          part = word.nil? ? Lifecycle::ProjectVersion::Part::Patch : Lifecycle::ProjectVersion::Part.try_deserialize(word)
          return T.must(word) if part.nil?

          current = Lifecycle::ProjectVersion.declared(root)
          raise VersionArgumentError, "release has no #{Lifecycle::ProjectVersion::FILE_NAME} to bump from — give the version (`dev release 1.2.0`)" if current.nil?

          bumped = Lifecycle::ProjectVersion.next(current, part)
          # The version in source is the one a landed cut bumped it to;
          # with its tag on HEAD, this run is that cut's retry and resumes
          # it rather than bumping past it (dev#901). An explicit version
          # still cuts.
          @cut.cut_at_head?(Lifecycle::ReleaseTag.new(current)) ? current : bumped
        end

        # The plan frame: what is being released from where, the notes,
        # and the numbered steps the verb is about to take.
        #
        # @param env [ReleaseEnv]
        # @param ui [Ui]
        # @return [void]
        sig { params(env: ReleaseEnv, ui: Ui).void }
        def show_plan(env, ui:)
          plan = env.plan
          ui.frame(plan_title(plan)) do
            ui.note("{{bold:Base:}} #{base_line(plan)}")
            ui.note("{{bold:Notes:}}")
            plan.notes.lines(chomp: true).each { |line| ui.note("  #{line}") }
            ui.note("{{bold:Steps:}}")
            steps(env).each_with_index { |step, index| ui.note("  #{index + 1}. #{step}") }
          end
        end

        # @param plan [Lifecycle::ReleaseCut::Plan]
        # @return [String]
        sig { params(plan: Lifecycle::ReleaseCut::Plan).returns(String) }
        def plan_title(plan)
          return "Resuming #{plan.tag}" if plan.resuming

          bump = plan.bump
          bump ? "Release: #{bump.from} → #{bump.to}" : "Release: #{plan.tag}"
        end

        # Which checkout is being released: branch, commit, distance from
        # the previous tag, and the drift from origin as last fetched — the
        # cut never pulls, so a stale checkout is reported here, for the
        # operator to weigh at the confirm.
        #
        # @param plan [Lifecycle::ReleaseCut::Plan]
        # @return [String]
        sig { params(plan: Lifecycle::ReleaseCut::Plan).returns(String) }
        def base_line(plan)
          since =
            if plan.resuming then "HEAD already tagged, nothing to cut"
            elsif plan.previous.nil? then "first release, no previous tag"
            else "#{plan.commits.size} commit#{"s" unless plan.commits.one?} since #{plan.previous}"
            end
          "#{plan.branch} @ #{plan.sha[0, Lifecycle::GitState::SHORT_SHA_LENGTH]} — #{since} (#{plan.drift})"
        end

        # @param env [ReleaseEnv]
        # @return [Array<String>] the steps, in the imperative
        sig { params(env: ReleaseEnv).returns(T::Array[String]) }
        def steps(env)
          plan = env.plan
          bump = plan.bump
          [
            plan.resuming || bump.nil? ? nil : "Bump #{Lifecycle::ProjectVersion::FILE_NAME} #{bump.from} → #{bump.to}",
            plan.resuming ? nil : "Tag #{plan.tag}",
            "Push #{plan.branch} + tag #{plan.tag} to #{Lifecycle::ReleaseCut::REMOTE}",
            "Create GitHub release #{plan.tag} as a draft",
            "Release #{env.targets.map(&:name).join(", ")} at the tag, each from the host that packages it",
            "Publish GitHub release #{plan.tag} with #{Lifecycle::Manifest::Release::FILE_NAME}" \
              "#{" (not latest: `deploy gh` designates it)" unless @designates_latest}",
          ].compact
        end

        # The tag's release: the one the forge holds (a draft a failed run
        # left, or one already published — a mutable repository still takes
        # assets onto it), or a fresh draft with the plan's notes.
        #
        # @param env [ReleaseEnv]
        # @param ui [Ui]
        # @return [GithubReleases::Found] the release's page and whether it is a draft to publish
        sig { params(env: ReleaseEnv, ui: Ui).returns(Lifecycle::GithubReleases::Found) }
        def find_or_create(env, ui:)
          found = @releases.find(env.tag)
          if found
            ui.note("{{v}} GitHub release #{env.tag} exists#{" as a draft" if found.draft} — releasing onto it#{" and publishing" if found.draft}")
            return found
          end

          page = ui.spin("Creating GitHub release #{env.tag}") do
            @releases.create(env.tag, title: env.tag.name, notes: env.plan.notes)
          end
          env.created = true
          Lifecycle::GithubReleases::Found.new(url: page, draft: true)
        end

        # A release nothing is left to do on: published, every build found
        # on it by the seam, `release.json` composed — a bare retry after
        # the whole release went through (HEAD still tagged, so the cut
        # resumes). Its manifest is read back, never written again: a
        # frozen release refuses the write, and the write would say
        # nothing new.
        #
        # @param env [ReleaseEnv]
        # @return [Lifecycle::Manifest::Release, nil] nil when the release still has a step to take
        sig { params(env: ReleaseEnv).returns(T.nilable(Lifecycle::Manifest::Release)) }
        def finished_release(env)
          return nil if env.release!.draft || env.done.size < env.targets.size

          @facts.released(env.tag)
        end

        # The builds whose unit's work is on the release the seam found:
        # a fact on, its asset among the release's, its build id from a
        # clean tree at the tag's commit — the check `after` makes, made
        # first so those units are not dispatched again. A release the
        # seam just created carries nothing, and is not asked.
        #
        # @param env [ReleaseEnv]
        # @param ui [Ui]
        # @return [Hash{Lifecycle::Target => Lifecycle::Manifest::Release::Archive}]
        sig { params(env: ReleaseEnv, ui: Ui).returns(T::Hash[Lifecycle::Target, Lifecycle::Manifest::Release::Archive]) }
        def already_released(env, ui:)
          return {} if env.created

          at_tag = Lifecycle::GitState.new(sha: @cut.sha(env.tag)[0, Lifecycle::GitState::SHORT_SHA_LENGTH], dirty: false)
          ui.spin("Reading each build's fact from #{env.tag}'s release") do
            assets = @releases.asset_names(env.tag)
            env.targets.filter_map do |target|
              entry = @facts.read(env.tag, target)&.archive
              [target, entry] if entry && assets.include?(entry.name) && entry.build_id.from?(at_tag)
            end.to_h
          end
        end

        # `--yes`, or the terminal's answer. No terminal is a refusal: a
        # release is never cut on an assumed yes, and never hangs on a
        # prompt nobody will see (ai-flow, the runner).
        #
        # @param args [Cli::ParsedArgs]
        # @param ui [Ui]
        # @return [void]
        # @raise [DeclinedError]
        # @raise [NoTerminalError]
        sig { params(args: Cli::ParsedArgs, ui: Ui).void }
        def confirm!(args, ui:)
          return if args.flag?(YES_FLAG)

          case ui.confirm(CONFIRM)
          when true then nil
          when false then raise DeclinedError, "aborted — nothing cut"
          else raise NoTerminalError, "no terminal to confirm at — pass #{YES_FLAG}"
          end
        end

        # `dev release <version> <target>` as itself for one release build:
        # it packages at the tag and uploads from wherever its placement
        # runs it; what it left on the forge is `after`'s to read.
        #
        # @param target [Lifecycle::Target]
        # @param tag [Lifecycle::ReleaseTag]
        # @param context [ExecutionContext]
        # @return [void]
        sig { params(target: Lifecycle::Target, tag: Lifecycle::ReleaseTag, context: ExecutionContext).void }
        def release_build(target, tag:, context:)
          words = [tag.version, target.name]
          @executor.execute(@unit, args: Cli::ParsedArgs.new(words:, positionals: words), context:)
        end

        # Every release build's entry, from its fact on the release, in
        # release order, each checked as the local store check once was:
        # the fact is on, its asset is on the release, and its build id was
        # stamped from a clean tree at the tag's commit. A build the seam
        # found already on was read there, and is not read again.
        #
        # @param env [ReleaseEnv]
        # @param sha [String] the tag's commit
        # @return [Array<Lifecycle::Manifest::Release::Archive>]
        # @raise [NotReleasedError]
        # @raise [ArtifactNotAtTagError]
        sig { params(env: ReleaseEnv, sha: String).returns(T::Array[Lifecycle::Manifest::Release::Archive]) }
        def released_entries(env, sha:)
          assets = @releases.asset_names(env.tag)
          at_tag = Lifecycle::GitState.new(sha: sha[0, Lifecycle::GitState::SHORT_SHA_LENGTH], dirty: false)
          env.targets.map do |target|
            entry = env.done[target] || @facts.read(env.tag, target)&.archive
            if entry.nil? || !assets.include?(entry.name)
              raise NotReleasedError,
                "#{target} is not on #{env.tag}'s release after its unit ran — " \
                  "#{entry ? "its fact names #{entry.name}, which is not among the release's assets" : "it has no fact on the release"}"
            end
            unless entry.build_id.from?(at_tag)
              raise ArtifactNotAtTagError,
                "#{target} released onto #{env.tag} as #{entry.build_id}, not from a clean tree at #{at_tag.sha} — a release carries what was packaged at its tag"
            end

            entry
          end
        end

        # The epilogue: what was released from where, each archive, the
        # warning when the forge left the release mutable, and the split's
        # hint — `release` deploys nothing.
        #
        # @param env [ReleaseEnv]
        # @param sha [String] the tag's commit
        # @param url [URI] the release's page
        # @param manifest [Lifecycle::Manifest::Release]
        # @param facts [Lifecycle::GithubReleases::Facts] the release as the forge holds it
        # @param finished [Boolean] whether the release was found finished rather than released now
        # @param ui [Ui]
        # @return [void]
        sig do
          params(
            env: ReleaseEnv, sha: String, url: URI::Generic, manifest: Lifecycle::Manifest::Release, facts: Lifecycle::GithubReleases::Facts,
            finished: T::Boolean, ui: Ui,
          ).void
        end
        def report(env, sha, url, manifest, facts:, finished:, ui:)
          headline = finished ? "#{env.tag} is already released" : "#{env.tag} released!"
          ui.note("{{v}} {{bold:#{headline}}} (#{sha[0, Lifecycle::GitState::SHORT_SHA_LENGTH]}, from #{env.plan.branch}) → #{url}")
          manifest.archives.each { |archive| ui.note("  #{archive.name} (#{archive.build_id})") }
          unless facts.immutable
            ui.note(
              "{{!}} #{env.tag}'s release is mutable: its tag and assets can still change, so no head may point at it — " \
                "enable immutable releases on the repository (#{Lifecycle::GithubReleases::IMMUTABLE_RELEASES_SETTING}) before the next release",
            )
          end
          ui.note("Nothing deployed — ship it: dev deploy <channel> --release #{env.tag.version}")
        end
      end
    end
  end
end
