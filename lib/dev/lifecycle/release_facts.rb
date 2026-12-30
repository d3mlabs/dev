# typed: strict
# frozen_string_literal: true

require "pathname"
require "time"
require "tmpdir"
require_relative "target"
require_relative "github_releases"
require_relative "manifest"
require_relative "release_tag"
require_relative "store"
require_relative "target_declaration"

module Dev
  module Lifecycle
    # What a release's hosts tell its cut, through the forge: one fact per
    # build (`<target>-<version>.release.json`, Manifest::ReleaseFact),
    # written by `dev release <version> <target>` on whichever host ran it,
    # after that build's assets are on — so a fact on the release means
    # its assets are. Facts are never merged on the hosts: each build's is
    # its own file, so two hosts finishing together write two files, and
    # the cut composes `release.json` from all of them before publishing.
    # A unit run again reads its own fact back to see its work is done.
    #
    # What is uploaded is written in this host's store first, in
    # `.releases/<tag>/` beside whatever assets this host gathered there —
    # the file as the forge holds it after the write, which `deploy
    # --release` downloads fresh over all the same.
    class ReleaseFacts
      extend T::Sig

      # @param releases [GithubReleases] the release archive on the forge
      # @param targets [Array<TargetDeclaration>] the project's declared targets, the manifests' grammar
      # @param store [Store] this host's store, whose `.releases/<tag>/` the files are written in
      # @param clock [Proc] the stamps' instant (injectable for tests)
      sig { params(releases: GithubReleases, targets: T::Array[TargetDeclaration], store: Store, clock: T.proc.returns(Time)).void }
      def initialize(releases:, targets:, store:, clock: -> { Time.now })
        @releases = releases
        @targets = targets
        @store = store
        @clock = clock
      end

      # One build's fact as the forge holds it now.
      #
      # @param tag [ReleaseTag]
      # @param target [Target]
      # @return [Manifest::ReleaseFact, nil] nil when no unit has recorded this build yet
      # @raise [GithubReleases::AssetMissingError] a tag with no release
      # @raise [GithubReleases::Error] a refused read
      # @raise [Manifest::MalformedManifestError]
      sig { params(tag: ReleaseTag, target: Target).returns(T.nilable(Manifest::ReleaseFact)) }
      def read(tag, target)
        name = Manifest::ReleaseFact.file_name_for(target, tag)
        return nil unless @releases.asset_names(tag).include?(name)

        Dir.mktmpdir("dev-release-fact-") do |tmp|
          dir = Pathname(tmp)
          @releases.download(tag, [name], into: dir)
          Manifest::ReleaseFact.read(dir / name, targets: @targets)
        end
      end

      # Record one build's fact: written in this host's `.releases/<tag>/`,
      # uploaded in place of any earlier one.
      #
      # @param tag [ReleaseTag]
      # @param entry [Manifest::Release::Archive] the build's entry
      # @return [Manifest::ReleaseFact] as uploaded
      # @raise [GithubReleases::FrozenError] the release is published and immutable
      # @raise [GithubReleases::Error] a refused write
      sig { params(tag: ReleaseTag, entry: Manifest::Release::Archive).returns(Manifest::ReleaseFact) }
      def record(tag, entry)
        fact = Manifest::ReleaseFact.new(stamp: Manifest::Stamp.now(now: @clock.call), tag: tag.name, archive: entry)
        upload(tag, fact)
        fact
      end

      # The release's `release.json` as the forge holds it now — what a
      # retry onto a finished release reads instead of writing.
      #
      # @param tag [ReleaseTag]
      # @return [Manifest::Release, nil] nil when the cut has not composed it yet
      # @raise [GithubReleases::AssetMissingError] a tag with no release
      # @raise [GithubReleases::Error] a refused read
      # @raise [Manifest::MalformedManifestError]
      sig { params(tag: ReleaseTag).returns(T.nilable(Manifest::Release)) }
      def released(tag)
        name = Manifest::Release::FILE_NAME
        return nil unless @releases.asset_names(tag).include?(name)

        Dir.mktmpdir("dev-release-manifest-") do |tmp|
          dir = Pathname(tmp)
          @releases.download(tag, [name], into: dir)
          Manifest::Release.read(dir, targets: @targets)
        end
      end

      # The release's `release.json`, composed by the cut from every build's
      # fact: the tag, its commit, the entries in release order.
      #
      # @param tag [ReleaseTag]
      # @param sha [String] the tag's commit
      # @param archives [Array<Manifest::Release::Archive>] every release build's entry, in order
      # @return [Manifest::Release] as uploaded
      # @raise [GithubReleases::FrozenError]
      # @raise [GithubReleases::Error]
      sig { params(tag: ReleaseTag, sha: String, archives: T::Array[Manifest::Release::Archive]).returns(Manifest::Release) }
      def release(tag, sha:, archives:)
        manifest = Manifest::Release.new(stamp: Manifest::Stamp.now(now: @clock.call), tag: tag.name, sha:, archives:)
        upload(tag, manifest)
        manifest
      end

      private

      # @param tag [ReleaseTag]
      # @param manifest [Manifest] written in the release's directory here, then uploaded
      # @return [void]
      sig { params(tag: ReleaseTag, manifest: Manifest).void }
      def upload(tag, manifest)
        dir = @store.release_dir(tag)
        dir.mkpath
        manifest.write(dir)
        @releases.upload(tag, [dir / manifest.file_name])
      end
    end
  end
end
