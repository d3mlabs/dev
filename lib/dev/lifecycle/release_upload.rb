# typed: strict
# frozen_string_literal: true

require_relative "artifact"
require_relative "exported_pins"
require_relative "git_state"
require_relative "github_releases"
require_relative "manifest"
require_relative "project_version"
require_relative "release_assets"
require_relative "release_facts"
require_relative "release_tag"
require_relative "store"

module Dev
  module Lifecycle
    # The forge half of `dev release <version> <target>`: one artifact onto
    # the GitHub release of its tag, from the host that packaged it. The
    # assets are gathered in this host's store, `.releases/<tag>/`, as
    # hard links to the slot's files under their release names
    # (ReleaseAssets: a split set's parts and a rewritten `MANIFEST`) —
    # where `deploy --release` on this host looks before downloading —
    # then uploaded with `--clobber`, then the build's fact is recorded
    # (ReleaseFacts), so a fact on the release means its assets are on.
    # The entry carries the pins the archive exports to a consumer of the
    # release, the ones it carries for the integrations and the ones its
    # build installs at a destination (ExportedPins), read from this
    # host's lock after the build.
    #
    # Make-like: the fact already on the forge is read first, and when it
    # names this build at this build id with its asset on, nothing is
    # gathered or uploaded — a retry of a release costs the done builds a
    # read, not their bytes again. The build id is the identity, not the
    # archive's digest: a current artifact is re-archived by `package`
    # (docs/lifecycle.md), and an archive of the same clean tree at the
    # same commit is the same release build by the rule that skipped its
    # compile — while the bytes the forge holds, hard-linked in this
    # host's `.releases/<tag>/` by the run that put them there, stay the
    # ones `release.json` will record.
    #
    # One rule, enforced where the data is: a release carries what was
    # packaged from a clean tree at its tag. Before the build runs
    # (`assert_releasable!`), the tree must be clean, its `VERSION` (when
    # it keeps one) the tag's, and the release must exist on the forge —
    # the cut creates it before any build is released. The tag's commit
    # itself is the cut's to check, against the build id the fact carries,
    # before publishing: a runner's checkout is a snapshot with no tags.
    class ReleaseUpload
      extend T::Sig

      # The tree is not the release's: uncommitted changes, or a `VERSION`
      # that is not the tag's.
      class NotAtReleaseError < RuntimeError; end

      # The tag has no release on the forge to upload to.
      class NoReleaseError < RuntimeError; end

      # What one unit left on the release: the build's entry, and whether
      # the forge already had it.
      class Uploaded < T::Struct
        const :entry, Manifest::Release::Archive
        const :already, T::Boolean
      end

      # @param releases [GithubReleases] the release archive on the forge
      # @param facts [ReleaseFacts] the per-build facts on the release
      # @param store [Store] this host's store, whose `.releases/<tag>/` gathers the assets
      # @param exports [ExportedPins] the pins each build's archive exports, from this host's lock
      sig { params(releases: GithubReleases, facts: ReleaseFacts, store: Store, exports: ExportedPins).void }
      def initialize(releases:, facts:, store:, exports:)
        @releases = releases
        @facts = facts
        @store = store
        @exports = exports
      end

      # Refuse before anything is built when the artifact could not be the
      # release's.
      #
      # @param tag [ReleaseTag]
      # @param state [GitState] the tree as it is now
      # @param version [String, nil] the version the project keeps in source; nil when none
      # @return [void]
      # @raise [NotAtReleaseError]
      # @raise [NoReleaseError]
      # @raise [GithubReleases::Error] a refused read
      sig { params(tag: ReleaseTag, state: GitState, version: T.nilable(String)).void }
      def assert_releasable!(tag, state:, version:)
        assert_clean!(tag, state)
        if version && version != tag.version
          raise NotAtReleaseError,
            "#{ProjectVersion::FILE_NAME} reads #{version}, not #{tag.version}: the tree is not at #{tag} — " \
              "a release carries what was packaged at its tag"
        end
        return unless @releases.find(tag).nil?

        raise NoReleaseError,
          "#{tag} has no release on the forge — `dev release #{tag.version}` creates it, then releases each build onto it"
      end

      # Put one artifact on the release: its assets, then its fact — or
      # nothing, when the fact already names it.
      #
      # @param artifact [Artifact] as the store holds it, just stamped
      # @param tag [ReleaseTag]
      # @return [Uploaded]
      # @raise [NotAtReleaseError] the artifact's stamp is not from a clean tree
      # @raise [GithubReleases::FrozenError] the release is published and immutable
      # @raise [GithubReleases::Error] a refused read or write
      # @raise [ReleaseAssets::UnnamedArchiveError]
      # @raise [ExportedPins::UnresolvedGraphError] the lock could not be read against dev.yml
      sig { params(artifact: Artifact, tag: ReleaseTag).returns(Uploaded) }
      def upload(artifact, tag:)
        assert_clean!(tag, artifact.manifest.state)
        on = already_on(tag, artifact)
        return Uploaded.new(entry: on, already: true) if on

        target = artifact.target
        gathered = ReleaseAssets.new(dir: @store.release_dir(tag))
          .gather(artifact, tag:, exports: @exports.exports(target), carries: @exports.carries(target), deps: @exports.deps(target))
        @releases.upload(tag, gathered.files)
        @facts.record(tag, gathered.archive)
        Uploaded.new(entry: gathered.archive, already: false)
      end

      private

      # The entry the forge already carries for this build at this build
      # id, when its fact is on and names an asset the release has. A fact
      # is recorded after the upload, so a fact on means its assets are —
      # a split set's parts with their MANIFEST; the asset check guards
      # against one removed by hand.
      #
      # @param tag [ReleaseTag]
      # @param artifact [Artifact]
      # @return [Manifest::Release::Archive, nil]
      sig { params(tag: ReleaseTag, artifact: Artifact).returns(T.nilable(Manifest::Release::Archive)) }
      def already_on(tag, artifact)
        fact = @facts.read(tag, artifact.target)
        return nil if fact.nil? || fact.archive.build_id != artifact.manifest.build_id
        return nil unless @releases.asset_names(tag).include?(fact.archive.name)

        fact.archive
      end

      # @param tag [ReleaseTag]
      # @param state [GitState]
      # @return [void]
      # @raise [NotAtReleaseError]
      sig { params(tag: ReleaseTag, state: GitState).void }
      def assert_clean!(tag, state)
        return if state.clean?

        raise NotAtReleaseError,
          "the tree is #{state.sha.nil? ? "not a checkout" : "not clean"}: an artifact packaged from it is not #{tag}'s — " \
            "a release carries what was packaged from a clean tree at its tag"
      end
    end
  end
end
