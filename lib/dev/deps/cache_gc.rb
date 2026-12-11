# typed: strict
# frozen_string_literal: true

require "set"
require "pathname"
require "dev/ui"
require_relative "local_store"
require_relative "lockfile"
require_relative "running_mounts"
require_relative "tree_retention"
require_relative "../actions_job_context"
require_relative "../cache_ttl"
require_relative "../elapsed_time"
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
    # A tree is kept for one of three reasons, and removed otherwise —
    # TreeRetention's rule, which `dev cache status` reports by:
    #
    # - it is a ROOT: a lock names it — this checkout's, or the one at the
    #   tip of the repo's default branch on the remote, which is what the
    #   next job on this host will need whatever this host built last;
    # - it is IN USE: a running container mounts it, or a job still running
    #   on this host holds a lease on it (a lease past TreeLease::MAX_AGE is
    #   a dead job's and holds nothing);
    # - it was USED within the TTL: bound by a `dev up` recently enough,
    #   whichever checkout or user did so.
    #
    # Every tree in the store is visited, not only the bases this lock
    # names, so a tree no lock anywhere names anymore is reclaimed once its
    # last use is older than the TTL. The job this gc runs in releases its
    # own leases first: the job is ending.
    #
    # The other tiers differ by orders of magnitude from the trees and from
    # each other, and have their own rules:
    #
    # - staging dirs older than an hour are a dead publisher's; younger
    #   ones are an extract in progress on another slot.
    # - docker content tags are pruned down to the live one.
    # - tool caches (bundler's, brew's, pip's download caches in the store)
    #   are left alone unless asked, and then dropped whole: their contents
    #   are the tool's, so dev never prunes inside one, and losing one costs
    #   a re-fetch, never correctness.
    #
    # What gc says, it says through its Ui: a frame per
    # tier that has something stale, a spin per removal (in-process, or a
    # captured engine call), a note per fact (a volume kept, and why; a
    # staging dir swept). A tier with nothing stale says nothing.
    class CacheGc
      extend T::Sig

      # Longer than any extract, shorter than anyone waits for a dead one.
      STAGING_MAX_AGE = T.let(60 * 60, Integer)

      # @param lockfile [Lockfile] this checkout's lock: its trees are roots
      # @param engine   [Dev::ContainerEngine] the invoking user's engine, so
      #   the in-use probes and image pruning see that user's daemon
      # @param store    [ArtifactStore] the store whose trees are reclaimed
      # @param ui       [Dev::Ui] what gc says its work through
      # @param prefix_volumes [Dev::PrefixVolumes] the engine's Linuxbrew
      #   prefix volumes, whose stale ones gc reclaims
      # @param main_lockfile [Lockfile, nil] the lock at the default branch's
      #   tip on the remote; its trees are roots too. nil when it could not
      #   be read (offline), in which case this checkout's lock is the one root
      # @param job [Dev::ActionsJob, nil] the job this gc ends, whose leases
      #   it releases; nil outside a job
      # @param mounts [RunningMounts] what the engine's running containers
      #   mount and run
      sig do
        params(
          lockfile: Lockfile,
          engine: Dev::ContainerEngine, ui: Dev::Ui,
          store: ArtifactStore,
          prefix_volumes: Dev::PrefixVolumes,
          main_lockfile: T.nilable(Lockfile),
          job: T.nilable(Dev::ActionsJob),
          mounts: RunningMounts,
        ).void
      end
      def initialize(lockfile:, engine:, ui:, store: LocalStore.new, prefix_volumes: Dev::PrefixVolumes.new(engine:),
        main_lockfile: nil, job: Dev::ActionsJobContext.job, mounts: RunningMounts.new(engine:))
        @lockfile = lockfile
        @engine = engine
        @store = store
        @ui = ui
        @prefix_volumes = prefix_volumes
        @main_lockfile = main_lockfile
        @job = job
        @mounts = mounts
      end

      # Reclaim the trees nothing keeps, the staging a dead publisher left,
      # and the images the lock no longer names.
      #
      # @param ttl       [Dev::CacheTtl] how long since a tree's last use it
      #   stays when neither a root nor in use; zero keeps roots and in-use
      #   trees only
      # @param images    [Array<Dev::EnvironmentImage>] the lock's image pins —
      #   the live set; every other tag of their repositories is stale
      # @param tool_caches [Boolean] also drop every tool cache whole
      # @return [void]
      sig { params(ttl: Dev::CacheTtl, images: T::Array[Dev::EnvironmentImage], tool_caches: T::Boolean).void }
      def gc(ttl: Dev::CacheTtl::DEFAULT, images: [], tool_caches: false)
        now = Time.now
        release_own_leases
        gc_staging(now:)
        gc_trees(ttl:, now:)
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

      # The job this gc ends holds nothing anymore.
      #
      # @return [void]
      sig { void }
      def release_own_leases
        job = @job
        @store.release_leases(job.lease_holder) if job
      end

      # Remove the staging directories a dead publisher left, one frame.
      #
      # @param now [Time]
      # @return [void]
      sig { params(now: Time).void }
      def gc_staging(now:)
        removed = @store.remove_stale_staging(before: now - STAGING_MAX_AGE)
        return if removed.empty?

        @ui.frame("Staging: #{removed.size} stale") do
          removed.each { |staging| @ui.note("{{v}} removed stale staging #{staging}") }
        end
      end

      # Remove every tree that is neither a root, nor in use, nor used within
      # the TTL. One frame per base with something to reclaim, oldest first.
      #
      # @param ttl [Dev::CacheTtl]
      # @param now [Time]
      # @return [void]
      sig { params(ttl: Dev::CacheTtl, now: Time).void }
      def gc_trees(ttl:, now:)
        retention = TreeRetention.new(lockfile: @lockfile, main_lockfile: @main_lockfile, store: @store, ttl:, mounts: @mounts.sources, now:)
        @store.trees.group_by { |tree| tree.path.dirname }.sort.each do |_base_dir, trees|
          stale = trees.reject { |tree| retention.verdict(tree).kept? }.sort_by(&:last_used_at)
          next if stale.empty?

          @ui.frame("Trees under #{T.must(stale.first).key.base}: #{stale.size} stale") do
            stale.each do |tree|
              @ui.spin("Removing #{tree.path} (last used #{Dev::ElapsedTime.format(now - tree.last_used_at)} ago)") { @store.remove_tree(tree.key) }
            end
          end
        end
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

        in_use_images = @mounts.image_refs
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
    end
  end
end
