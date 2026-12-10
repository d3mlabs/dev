# typed: strict
# frozen_string_literal: true

require "dev/lifecycle"
require_relative "flag"
require_relative "parsed_args"

module Dev
  module Cli
    # What `dev deploy <channel>` makes of its argv: the shipments — one
    # archive per target the channel accepts — selected from a **source**,
    # never built, never guessed. A deploy is the channel, whole: the
    # accept set (`targets:`, decided down to the config at load) is the
    # shape of one shipment and the head moves once to it, so nothing here
    # narrows or widens it — no positional, no `--config`, no `--force`.
    # The verb's flags are consumed here and never reach the protocol.
    #
    # The source decides the track. Without `--release` it is the
    # **store**: working artifacts, the testing track; a missing one is
    # refused with the `dev package` that would make it, a stale one — not
    # packaged from a clean tree at this commit — unless `--allow-stale`, and
    # then reported. With `--release <version>` it is the **release** on the
    # forge: its `release.json` says which archives it carries,
    # the accepted ones are downloaded and sha-checked (ReleaseArchives), and
    # they ship on the live track; a target the release has no archive of is
    # refused — a release is cut whole or not at all, deploy adds nothing to
    # it — and `--allow-stale` has nothing to allow, a tag being immutable.
    #
    # Each shipment carries what its build exports across the release
    # boundary: a release's archive as `release.json` recorded it, a store
    # artifact as this host's lock says now (Lifecycle::ExportedPins — the
    # artifact was packaged from this checkout, and a stale one is refused
    # above), so a publisher that declares what it ships was built against
    # reads one fact whichever source it came from.
    #
    # The channel, the two sources and the lock's exports are fixed for a
    # run and constructor-owned; the args and the tree's state are per call.
    class DeploySelector
      extend T::Sig

      ALLOW_STALE_FLAG = "--allow-stale"
      RELEASE_FLAG = "--release"

      FLAGS = T.let(
        [
          Cli::Flag.new(RELEASE_FLAG, takes_value: true, desc: "ship the archives of this release, downloaded and verified, on the live track"),
          Cli::Flag.new(ALLOW_STALE_FLAG, desc: "ship an artifact not packaged from a clean tree at this commit"),
        ].freeze,
        T::Array[Cli::Flag],
      )

      # What ships: the shipments in accept order, which of them are stale
      # (allowed through by `--allow-stale`; none from a release), and the
      # track they land on — decided by where they came from: testing
      # from the store, live from a release.
      class Selection < T::Struct
        const :shipments, T::Array[Lifecycle::Shipment]
        const :stale, T::Array[Lifecycle::Shipment]
        const :track, Lifecycle::Track
      end

      # A positional: a deploy ships the channel whole and takes no target.
      class UnexpectedArgumentError < ArgumentError; end

      # `--allow-stale` beside `--release`: a release's archives are at their
      # tag by construction, so the flag would excuse nothing.
      class AllowStaleWithReleaseError < ArgumentError; end

      # The store holds no artifact of an accepted target.
      class MissingArtifactError < RuntimeError; end

      # A selected artifact was not packaged from a clean tree at this
      # commit, and `--allow-stale` was not given.
      class StaleArtifactError < RuntimeError; end

      # The release carries no archive of an accepted target.
      class NotInReleaseError < RuntimeError; end

      # @param channel [Lifecycle::Channel] the destination
      # @param store [Lifecycle::Store] where the working artifacts are
      # @param release_archives [Lifecycle::ReleaseArchives] where a release's are
      # @param exports [Lifecycle::ExportedPins] what a store artifact's build exports, from this host's lock
      sig do
        params(
          channel: Lifecycle::Channel, store: Lifecycle::Store, release_archives: Lifecycle::ReleaseArchives, exports: Lifecycle::ExportedPins,
        ).void
      end
      def initialize(channel:, store:, release_archives:, exports:)
        @channel = channel
        @store = store
        @release_archives = release_archives
        @exports = exports
      end

      # The shipments the args select for the channel.
      #
      # @param args [Cli::ParsedArgs] parsed against FLAGS (and the verb's own)
      # @param state [Lifecycle::GitState] the tree now, what staleness is read against
      # @return [Selection]
      # @raise [UnexpectedArgumentError]
      # @raise [AllowStaleWithReleaseError]
      # @raise [MissingArtifactError]
      # @raise [StaleArtifactError]
      # @raise [NotInReleaseError]
      # @raise [Lifecycle::ReleaseTag::InvalidVersionError] for a `--release` that names no tag
      # @raise [Lifecycle::ReleaseArchives::NoReleaseError, Lifecycle::ReleaseArchives::TagMismatchError,
      #   Lifecycle::ReleaseArchives::ChecksumMismatchError, Lifecycle::GithubReleases::Error] reading the release
      # @raise [Lifecycle::Store::MisnamedArtifactError, Lifecycle::Manifest::MalformedManifestError]
      # @raise [Lifecycle::ExportedPins::UnresolvedGraphError] reading what a store artifact exports from the lock
      sig { params(args: Cli::ParsedArgs, state: Lifecycle::GitState).returns(Selection) }
      def select(args, state:)
        unless args.positionals.empty?
          raise UnexpectedArgumentError,
            "deploy ships the channel whole and takes no target: got #{args.positionals.map(&:inspect).join(", ")} — " \
              "channel '#{@channel}' ships #{@channel.targets.map(&:name).join(", ")}, as its `targets:` declares"
        end

        version = args.value(RELEASE_FLAG)
        return from_store(args.flag?(ALLOW_STALE_FLAG), state) if version.nil?

        if args.flag?(ALLOW_STALE_FLAG)
          raise AllowStaleWithReleaseError, "#{ALLOW_STALE_FLAG} excuses nothing under #{RELEASE_FLAG}: a release's archives are at their tag"
        end

        from_release(Lifecycle::ReleaseTag.new(version))
      end

      private

      # The store's selection: one artifact per accepted target, staleness
      # read against the tree, the testing track.
      #
      # @param allow_stale [Boolean] `--allow-stale`
      # @param state [Lifecycle::GitState]
      # @return [Selection]
      # @raise [MissingArtifactError]
      # @raise [StaleArtifactError]
      sig { params(allow_stale: T::Boolean, state: Lifecycle::GitState).returns(Selection) }
      def from_store(allow_stale, state)
        artifacts = @channel.targets.map { |target| artifact!(target) }
        stale = artifacts.reject { |artifact| artifact.current?(state) }
        unless stale.empty? || allow_stale
          raise StaleArtifactError,
            "#{stale.map { |artifact| "#{artifact.name} (#{artifact.manifest.build_id})" }.join(", ")} " \
              "#{stale.one? ? "was" : "were"} not packaged from a clean tree at this commit — `dev package` again, " \
              "or #{ALLOW_STALE_FLAG} to ship as is"
        end

        shipments = artifacts.to_h { |artifact| [artifact, shipment_of(artifact)] }
        Selection.new(shipments: shipments.values, stale: stale.map { |artifact| shipments.fetch(artifact) }, track: Lifecycle::Track::Testing)
      end

      # A store artifact as a shipment, with what its build exports,
      # carries and installs read from this host's lock.
      #
      # @param artifact [Lifecycle::Artifact]
      # @return [Lifecycle::Shipment]
      # @raise [Lifecycle::ExportedPins::UnresolvedGraphError]
      sig { params(artifact: Lifecycle::Artifact).returns(Lifecycle::Shipment) }
      def shipment_of(artifact)
        target = artifact.target
        Lifecycle::Shipment.of_artifact(
          artifact, exports: @exports.exports(target), carries: @exports.carries(target), deps: @exports.deps(target),
        )
      end

      # The release's selection: one of its archives per accepted target,
      # downloaded and verified, the live track.
      #
      # @param tag [Lifecycle::ReleaseTag]
      # @return [Selection]
      # @raise [NotInReleaseError]
      sig { params(tag: Lifecycle::ReleaseTag).returns(Selection) }
      def from_release(tag)
        release = @release_archives.manifest(tag)
        entries = @channel.targets.map { |target| archive!(target, release, tag) }
        Selection.new(shipments: @release_archives.fetch(entries, release:, tag:), stale: [], track: Lifecycle::Track::Live)
      end

      # @param target [Lifecycle::Target] an accepted target
      # @return [Lifecycle::Artifact] the store's
      # @raise [MissingArtifactError]
      sig { params(target: Lifecycle::Target).returns(Lifecycle::Artifact) }
      def artifact!(target)
        artifact = @store.artifact(target)
        return artifact unless artifact.nil?

        raise MissingArtifactError,
          "no artifact of #{target} in the store — `dev package #{target}` first; deploy never builds"
      end

      # @param target [Lifecycle::Target] an accepted target
      # @param release [Lifecycle::Manifest::Release] what the release carries
      # @param tag [Lifecycle::ReleaseTag] for the message
      # @return [Lifecycle::Manifest::Release::Archive]
      # @raise [NotInReleaseError]
      sig do
        params(target: Lifecycle::Target, release: Lifecycle::Manifest::Release, tag: Lifecycle::ReleaseTag)
          .returns(Lifecycle::Manifest::Release::Archive)
      end
      def archive!(target, release, tag)
        archive = release.archive(target)
        return archive unless archive.nil?

        raise NotInReleaseError,
          "#{tag} carries no archive of #{target}; it carries #{release.archives.map { |entry| entry.target.name }.join(", ")} — " \
            "a release ships what `release:` cut into it; deploy adds nothing"
      end
    end
  end
end
