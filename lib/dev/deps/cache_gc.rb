# typed: strict
# frozen_string_literal: true

require "set"
require "pathname"
require "dev/ui"
require_relative "local_store"
require_relative "lockfile"
require_relative "tree_integrations"
require_relative "../container_engine"
require_relative "../environment_image"
require_relative "../prefix_volumes"

module Dev
  module Deps
    # Garbage-collects the host-side caches dev owns, surfaced as `dev cache gc`.
    #
    # dev owns the artifact store (version-keyed trees, content-addressed
    # blobs) and the lock's docker images, so it also owns the policy
    # for reclaiming them. A workflow only *schedules* this; it never reaches
    # into the layout itself — nor does this class: trees are enumerated and
    # removed through the store.
    #
    # Size-tiered retention, because the tiers differ by orders of magnitude:
    #
    # - tree versions (multi-GB each: the ~30GB engine, ~15GB server) get a
    #   TIGHT default keep, since a few stale versions dwarf everything else.
    # - orphan staging dirs (from a killed install) are always reclaimable.
    # - docker content tags are pruned down to the live one.
    # - tool caches (bundler's, brew's, pip's download caches in the store)
    #   are left alone unless asked, and then dropped whole: their contents
    #   are the tool's, so dev never prunes inside one, and losing one costs
    #   a re-fetch, never correctness.
    #
    # Two invariants make this safe under concurrency (multiple jobs/branches):
    #
    # - LOCKED versions (current lockfiles) are never evicted — the next build
    #   would just reinstall them.
    # - IN-USE versions (mounted by a running container) are never evicted —
    #   removing a directory a job has mounted would corrupt that job.
    #
    # What gc says, it says through its Ui: a frame per
    # tier that has something stale, a spin per removal (in-process, or a
    # captured engine call), a note per fact (a volume kept, and why; an
    # orphan already swept). A tier with nothing stale says nothing.
    class CacheGc
      extend T::Sig

      DEFAULT_KEEP = 2

      # @param lockfile [Lockfile] source of locked deps (tree identity + version)
      # @param engine   [Dev::ContainerEngine] the invoking user's engine, so
      #   the in-use probes and image pruning see that user's daemon
      # @param store    [ArtifactStore] the store whose trees are reclaimed
      # @param ui       [Dev::Ui] what gc says its work through
      # @param prefix_volumes [Dev::PrefixVolumes] the engine's Linuxbrew
      #   prefix volumes, whose stale ones gc reclaims
      sig do
        params(
          lockfile: Lockfile,
          engine: Dev::ContainerEngine,
          store: ArtifactStore,
          ui: Dev::Ui,
          prefix_volumes: Dev::PrefixVolumes,
        ).void
      end
      def initialize(lockfile:, engine:, store: LocalStore.new, ui: Dev::NoUi.new, prefix_volumes: Dev::PrefixVolumes.new(engine:))
        @lockfile = lockfile
        @engine = engine
        @store = store
        @ui = ui
        @prefix_volumes = prefix_volumes
      end

      # Reclaim stale tree versions and the images the lock no longer names.
      #
      # @param keep      [Integer] versions to retain per tree base (locked and
      #   in-use versions are always retained, even beyond this count)
      # @param images    [Array<Dev::EnvironmentImage>] the lock's image pins —
      #   the live set; every other tag of their repositories is stale
      # @param tool_caches [Boolean] also drop every tool cache whole
      # @return [void]
      sig { params(keep: Integer, images: T::Array[Dev::EnvironmentImage], tool_caches: T::Boolean).void }
      def gc(keep: DEFAULT_KEEP, images: [], tool_caches: false)
        in_use = running_mount_sources
        gc_trees(keep: keep, in_use: in_use)
        gc_docker(images: images)
        gc_prefix_volumes
        gc_tool_caches if tool_caches
      end

      private

      # Drop the Linuxbrew prefix volumes nothing will mount again — a host
      # user's that is gone, Linux's bare `dev-linuxbrew` from before the
      # per-user split — unless a container from before still mounts one:
      # that container is its checkout's `dev container up` to recreate,
      # and the volume goes on the gc after.
      #
      # @return [void]
      sig { void }
      def gc_prefix_volumes
        stale = @prefix_volumes.stale
        return if stale.empty?

        @ui.frame("Prefix volumes: #{stale.size} stale") do
          stale.each do |volume|
            reason = volume.user ? "no host user #{volume.user}" : "no host user"
            if volume.mounted_by.empty?
              @ui.spin("Removing prefix volume #{volume.name} (#{reason})") { @prefix_volumes.remove!(volume) }
            else
              @ui.note("keeping prefix volume #{volume.name} (#{reason}) — mounted by #{volume.mounted_by.join(", ")} " \
                       "(dev container up there recreates it)")
            end
          end
        end
      end

      # Drop every tool cache, each as a unit.
      #
      # @return [void]
      sig { void }
      def gc_tool_caches
        tools = @store.tool_caches
        return if tools.empty?

        @ui.frame("Tool caches: #{tools.size}") do
          tools.each do |tool|
            @ui.spin("Removing tool cache #{@store.tool_cache(tool)}") { @store.remove_tool_cache(tool) }
          end
        end
      end

      # Per locked base (and platform, for a platform-keyed tree), keep the
      # locked version + in-use versions + the newest others up to `keep`;
      # remove the rest and any orphan staging dirs. One frame per base with
      # something to reclaim.
      #
      # @param keep   [Integer]
      # @param in_use [Set<String>] absolute host paths mounted by live containers
      # @return [void]
      sig { params(keep: Integer, in_use: T::Set[String]).void }
      def gc_trees(keep:, in_use:)
        locked_versions_by_base.each do |(base, platform), locked|
          orphans = @store.remove_orphan_staging(base, platform:)
          stale = stale_versions(base, platform, locked: locked, keep: keep, in_use: in_use)
          next if orphans.empty? && stale.empty?

          @ui.frame("Trees under #{[base, platform].compact.join("/")}: #{stale.size} stale") do
            orphans.each { |staging| @ui.note("{{v}} removed orphan staging #{staging}") }
            stale.each do |version|
              @ui.spin("Removing #{tree_path(base, platform, version)}") do
                @store.remove_tree(TreeKey.new(base:, platform:, version:))
              end
            end
          end
        end
      end

      # The lock's tree deps grouped by where their integration places them:
      # one base per identity, however many names the lock gives it — and,
      # for a platform-keyed tree, the platform under the base, which is a
      # directory of versions and never a version itself: this host's gc
      # walks the subtree this host publishes to, and another platform's
      # subtree beside it is nothing to reclaim. The version is the key's,
      # not the pin's: a url source is keyed by its digest while its pin
      # version is a display label, or nothing.
      #
      # @return [Hash{Array(String, String|nil) => Set<String>}] [base, platform] => locked versions
      sig { returns(T::Hash[[String, T.nilable(String)], T::Set[String]]) }
      def locked_versions_by_base
        @lockfile.read.each_with_object({}) do |dep, acc|
          integration = TREE_INTEGRATIONS[dep.integration]
          next unless integration

          key = integration.tree_key(dep)
          (acc[[key.base, key.platform]] ||= Set.new) << key.version
        end
      end

      # The versions under a base (and platform) to remove: neither locked,
      # nor among the newest `keep`, nor mounted by a live container.
      #
      # @param base     [String] tree base
      # @param platform [String, nil] the platform under it, for a platform-keyed tree
      # @param locked   [Set<String>]
      # @param keep     [Integer]
      # @param in_use   [Set<String>]
      # @return [Array<String>] newest first
      sig do
        params(
          base: String,
          platform: T.nilable(String),
          locked: T::Set[String],
          keep: Integer,
          in_use: T::Set[String],
        ).returns(T::Array[String])
      end
      def stale_versions(base, platform, locked:, keep:, in_use:)
        # Newest first, so the retained "others" are the most recently used.
        versions = @store.tree_versions(base, platform:).sort_by { |v| -File.mtime(tree_path(base, platform, v)).to_f }

        keepers = Set.new(locked)
        versions.each { |v| keepers << v if keepers.size < keep }

        versions.reject { |version| keepers.include?(version) || mounted?(tree_path(base, platform, version).to_s, in_use) }
      end

      # @param base [String] tree base
      # @param platform [String, nil]
      # @param version [String]
      # @return [Pathname]
      sig { params(base: String, platform: T.nilable(String), version: String).returns(Pathname) }
      def tree_path(base, platform, version)
        @store.tree_path(TreeKey.new(base:, platform:, version:))
      end

      # Whether path is mounted by a live container (exact dir or an ancestor).
      #
      # @param path   [String]
      # @param in_use [Set<String>]
      # @return [Boolean]
      sig { params(path: String, in_use: T::Set[String]).returns(T::Boolean) }
      def mounted?(path, in_use)
        in_use.any? { |source| source == path || source.start_with?("#{path}/") || path.start_with?("#{source}/") }
      end

      # Host paths mounted by every running container, through the injected
      # engine (whose capture is best-effort: a docker failure yields an empty
      # set rather than blocking GC — the locked-version guard still holds).
      #
      # @return [Set<String>]
      sig { returns(T::Set[String]) }
      def running_mount_sources
        ids = @engine.capture(["ps", "-q"]).split("\n").map(&:strip).reject(&:empty?)
        return Set.new if ids.empty?

        sources = @engine.capture(["inspect", "--format", "{{range .Mounts}}{{.Source}}\n{{end}}", *ids])
        Set.new(sources.split("\n").map(&:strip).reject(&:empty?))
      end

      # Remove every tag of each pinned image's repository that is not the
      # lock's ref and backs no running container. The lock is the live set
      # (one digest tag per lock change, ~5 GB each) and the repository is
      # the project's own, so nothing another project owns is in scope; a
      # project pinning no image asks docker nothing.
      #
      # @param images [Array<Dev::EnvironmentImage>] the lock's image pins
      sig { params(images: T::Array[Dev::EnvironmentImage]).void }
      def gc_docker(images:)
        return if images.empty?

        in_use_images = running_image_refs
        images.each do |image|
          tags = @engine.capture(["images", image.repository, "--format", "{{.Repository}}:{{.Tag}}"])
            .split("\n").map(&:strip).reject(&:empty?)
          stale = tags.reject { |tag| tag == image.ref || in_use_images.include?(tag) }
          next if stale.empty?

          @ui.frame("Images of #{image.repository}: #{stale.size} stale") do
            stale.each do |tag|
              # The engine's output is discarded, so the call is captured: a spin.
              @ui.spin("Removing image #{tag}") { @engine.run(["rmi", tag], out: File::NULL, err: File::NULL) }
            end
          end
        end
      end

      # @return [Set<String>] image refs of running containers
      sig { returns(T::Set[String]) }
      def running_image_refs
        Set.new(@engine.capture(["ps", "--format", "{{.Image}}"]).split("\n").map(&:strip).reject(&:empty?))
      end
    end
  end
end
