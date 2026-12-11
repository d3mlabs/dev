# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/cache_ttl"
require "dev/ui"
require_relative "artifact"
require_relative "git_state"
require_relative "store"

module Dev
  module Lifecycle
    # Garbage-collects one project's artifact store, the lifecycle half of
    # `dev cache gc` (Deps::CacheGc is the dependencies' half). The store
    # owns the layout and does the enumerating and removing; this class
    # owns the policy over what is stale:
    #
    # - A build directory whose `build-id.json` is of a clean tree at HEAD
    #   is **current** and kept whole, stage and archive: `package` at the
    #   same commit re-archives the stage and skips the compile, so the
    #   stage is the product of the current build, not scrap.
    # - A build directory stamped from another commit, or from a dirty
    #   tree, is reclaimed whole: the next `package` empties it anyway.
    # - A build directory no declared target accounts for (an orphan) is
    #   reclaimed.
    # - A build directory without a manifest is kept: a `dev build` whose
    #   `package --no-build` is still to come, and nothing stamped says it
    #   is stale.
    # - `.releases/<tag>/` directories are a cache of the forge's assets
    #   (`deploy --release` downloads and verifies): one written within the
    #   TTL is kept, the rest reclaimed.
    # - A channel's scratch (`.<channel>/`) is the publisher's and is left
    #   alone.
    #
    # Outside a checkout nothing is known to be stale, and every artifact
    # is kept. What gc says, it says through its Ui, in CacheGc's shape: a
    # frame per tier that has something stale, a spin per removal; a tier
    # with nothing stale says nothing.
    class StoreGc
      extend T::Sig

      # @param store [Store] the project's store, whose directories are reclaimed
      # @param ui [Dev::Ui] what gc says its work through
      sig { params(store: Store, ui: Dev::Ui).void }
      def initialize(store:, ui:)
        @store = store
        @ui = ui
      end

      # Reclaim the stale artifact directories and the release downloads
      # past the TTL.
      #
      # @param state [GitState] the tree as it is now; its commit is what
      #   an artifact must be clean at to be current
      # @param ttl [Dev::CacheTtl] how long since it was written a release
      #   download stays
      # @return [void]
      # @raise [Store::MisnamedArtifactError]
      # @raise [Manifest::MalformedManifestError]
      sig { params(state: GitState, ttl: Dev::CacheTtl).void }
      def gc(state:, ttl:)
        gc_artifacts(state)
        gc_releases(ttl)
      end

      private

      # Remove the artifacts that are not clean at the tree's commit and
      # the directories no declared build accounts for, under one frame.
      #
      # @param state [GitState]
      # @return [void]
      sig { params(state: GitState).void }
      def gc_artifacts(state)
        stale = stale_artifacts(state)
        orphans = @store.orphans
        return if stale.empty? && orphans.empty?

        @ui.frame("Artifacts under #{@store.root}: #{stale.size + orphans.size} stale") do
          stale.each do |artifact|
            @ui.spin("Removing #{artifact.dir} (#{artifact.manifest.build_id}; HEAD is #{state.sha})") { @store.remove(artifact.dir) }
          end
          orphans.each do |directory|
            @ui.spin("Removing #{directory} (no target declares #{directory.basename})") { @store.remove(directory) }
          end
        end
      end

      # The stamped artifacts not packaged from a clean tree at the commit
      # the tree is at now. None outside a checkout: with no commit to
      # measure against, nothing is known to be stale.
      #
      # @param state [GitState]
      # @return [Array<Artifact>]
      sig { params(state: GitState).returns(T::Array[Artifact]) }
      def stale_artifacts(state)
        return [] if state.sha.nil?

        @store.artifacts.reject { |artifact| artifact.manifest.clean_at?(state.sha) }
      end

      # Remove the release directories written longer ago than the TTL,
      # oldest first.
      #
      # @param ttl [Dev::CacheTtl]
      # @return [void]
      sig { params(ttl: Dev::CacheTtl).void }
      def gc_releases(ttl)
        now = Time.now
        stale = @store.release_dirs.select { |directory| ttl.expired?(directory.mtime, now:) }.sort_by { |directory| directory.mtime.to_f }
        return if stale.empty?

        @ui.frame("Releases under #{@store.releases_dir}: #{stale.size} stale") do
          stale.each { |directory| @ui.spin("Removing #{directory}") { @store.remove(directory) } }
        end
      end
    end
  end
end
