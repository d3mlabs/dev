# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "set"
require_relative "../cache_ttl"
require_relative "artifact_store"
require_relative "lockfile"
require_relative "tree_integrations"

module Dev
  module Deps
    # Why a published tree stays, or that it goes: the one rule `dev cache
    # gc` removes by and `dev cache status` reports by. A tree is kept for
    # the first of these that holds, and is stale otherwise:
    #
    # - ROOT: a lock names it — this checkout's, or the project's at the
    #   default branch's tip on the remote;
    # - MOUNTED: a running container mounts it (the tree, a parent, or a
    #   path inside it);
    # - LEASED: a job still running on this host holds an unexpired lease;
    # - USED: its last use is within the TTL.
    class TreeRetention
      extend T::Sig

      # The answer for one tree: why it stays, or that it goes, with the
      # detail an operator reads — which lock, which container, which job,
      # how long ago.
      class Verdict < T::Struct
        extend T::Sig

        const :kind, Symbol
        const :detail, String

        # @return [Boolean]
        sig { returns(T::Boolean) }
        def kept?
          kind != :stale
        end

        # `root: this checkout's deps.lock`, `mounted: snappy-dev`,
        # `leased: acme-widget-7-1-build`, `used 2d ago`, or
        # `used 41d ago — next gc removes it`.
        #
        # @return [String]
        sig { returns(String) }
        def to_s
          case kind
          when :used then "used #{detail} ago"
          when :stale then "used #{detail} ago — next gc removes it"
          else "#{kind}: #{detail}"
          end
        end
      end

      THIS_LOCK = "this checkout's deps.lock"
      MAIN_LOCK = "the default branch's deps.lock"
      BOTH_LOCKS = "this checkout's and the default branch's deps.lock"

      # @param lockfile [Lockfile] this checkout's lock
      # @param main_lockfile [Lockfile, nil] the default branch's, when read
      # @param store [ArtifactStore] where a pin's tree would be
      # @param ttl [Dev::CacheTtl]
      # @param mounts [Hash{String => String}] host path mounted → container name
      # @param now [Time]
      sig do
        params(
          lockfile: Lockfile, main_lockfile: T.nilable(Lockfile), store: ArtifactStore,
          ttl: Dev::CacheTtl, mounts: T::Hash[String, String], now: Time,
        ).void
      end
      def initialize(lockfile:, main_lockfile:, store:, ttl:, mounts:, now: Time.now)
        @ttl = ttl
        @mounts = mounts
        @now = now
        @roots = T.let(root_labels(lockfile, main_lockfile, store), T::Hash[String, String])
      end

      # @param tree [PublishedTree]
      # @return [Verdict]
      sig { params(tree: PublishedTree).returns(Verdict) }
      def verdict(tree)
        path = tree.path.to_s
        root = @roots[path]
        return Verdict.new(kind: :root, detail: root) if root

        container = mounting_container(path)
        return Verdict.new(kind: :mounted, detail: container) if container

        lease = tree.leases.reject { |candidate| candidate.expired?(now: @now) }.min_by(&:held_at)
        return Verdict.new(kind: :leased, detail: lease.holder) if lease

        age = self.class.age(@now - tree.last_used_at)
        Verdict.new(kind: @ttl.expired?(tree.last_used_at, now: @now) ? :stale : :used, detail: age)
      end

      class << self
        extend T::Sig

        # @param seconds [Numeric]
        # @return [String] "3d", "5h", "12m"
        sig { params(seconds: Numeric).returns(String) }
        def age(seconds)
          case seconds
          when 0...3600 then "#{(seconds / 60).to_i}m"
          when 3600...86_400 then "#{(seconds / 3600).to_i}h"
          else "#{(seconds / 86_400).to_i}d"
          end
        end
      end

      private

      # The path of every tree the locks name, labelled by which lock. One
      # path per identity and version, however many names a lock gives it
      # — and, for a platform-keyed tree, the version under this host's
      # platform; another platform's tree of the same version is a tree of
      # its own. The version is the key's, not the pin's: a url source is
      # keyed by its digest while its pin version is a display label, or
      # nothing.
      #
      # @param lockfile [Lockfile]
      # @param main_lockfile [Lockfile, nil]
      # @param store [ArtifactStore]
      # @return [Hash{String => String}] tree path → lock label
      sig { params(lockfile: Lockfile, main_lockfile: T.nilable(Lockfile), store: ArtifactStore).returns(T::Hash[String, String]) }
      def root_labels(lockfile, main_lockfile, store)
        this = tree_paths(lockfile, store)
        main = main_lockfile ? tree_paths(main_lockfile, store) : Set.new
        (this | main).to_h do |path|
          [path, this.include?(path) ? (main.include?(path) ? BOTH_LOCKS : THIS_LOCK) : MAIN_LOCK]
        end
      end

      # @param lockfile [Lockfile]
      # @param store [ArtifactStore]
      # @return [Set<String>]
      sig { params(lockfile: Lockfile, store: ArtifactStore).returns(T::Set[String]) }
      def tree_paths(lockfile, store)
        lockfile.pins.each_with_object(Set.new) do |dep, paths|
          integration = TREE_INTEGRATIONS[dep.integration]
          next unless integration

          paths << store.tree_path(integration.tree_key(dep)).to_s
        end
      end

      # The container mounting the path — the exact dir, an ancestor, or a
      # path inside it.
      #
      # @param path [String]
      # @return [String, nil]
      sig { params(path: String).returns(T.nilable(String)) }
      def mounting_container(path)
        @mounts.each do |source, container|
          return container if source == path || source.start_with?("#{path}/") || path.start_with?("#{source}/")
        end
        nil
      end
    end
  end
end
