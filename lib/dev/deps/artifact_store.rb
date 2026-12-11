# typed: strict
# frozen_string_literal: true

require "pathname"
require "sorbet-runtime"

module Dev
  module Deps
    # Names one version-keyed tree in an ArtifactStore.
    #
    # `base` is the tree's home under the data root, derived by the
    # integration from the dep's identity (e.g. "~/.dev/gh/EpicGames/UnrealEngine"
    # from the repo slug); the store decides where that lands on disk. `platform` separates builds
    # that are only valid on one OS/arch (a compiled Ruby, native gems) when
    # one data root serves several — the host and the container it mounts
    # the root into. `marker` is the file a published tree carries, holding
    # its version; it is part of the key so trees published by earlier devs
    # under their integration's marker name stay addressable.
    class TreeKey < T::Struct
      DEFAULT_MARKER = ".dev-artifact"

      const :base, String
      const :version, String
      const :marker, String, default: DEFAULT_MARKER
      const :platform, T.nilable(String), default: nil
    end

    # A job's hold on a published tree: the job bound or published the
    # tree and has not ended. Held as a file in the tree beside its marker,
    # named for the holder, so every user of the data root sees it.
    class TreeLease < T::Struct
      extend T::Sig

      PREFIX = ".dev-lease-"

      # Leases outlive their job when the job dies without its trailing gc;
      # one older than this is nobody's.
      MAX_AGE = T.let(24 * 60 * 60, Integer)

      const :holder, String
      const :path, Pathname
      const :held_at, Time

      # @param now [Time]
      # @return [Boolean] whether the lease is past MAX_AGE
      sig { params(now: Time).returns(T::Boolean) }
      def expired?(now: Time.now)
        now - held_at > MAX_AGE
      end
    end

    # One tree as the store holds it: where it is, how it is addressed, when
    # it was last bound, and which jobs hold it.
    class PublishedTree < T::Struct
      extend T::Sig

      const :key, TreeKey
      const :path, Pathname
      const :last_used_at, Time
      const :leases, T::Array[TreeLease]

      # @return [String]
      sig { returns(String) }
      def version
        key.version
      end
    end

    # Port: where dependency artifacts live, however they are backed.
    #
    # Two shapes of artifact share one store because they share one policy
    # (content-addressed, immutable once published, versions side by side,
    # reclaimed by `dev cache gc`):
    #
    # - **trees** — version-keyed directories (the engine, a server depot,
    #   a toolchain Ruby). Built in staging and published atomically — or, for
    #   a build that bakes its own path, built in place with the marker last
    #   — and found by their marker. A published tree is never replaced.
    # - **blobs** — content-addressed files (downloaded archives), keyed by
    #   the path the Repository builds: "<integration>/<name>-<version>-<hash>.ext".
    #
    # Beside them, **workdirs**: platform-keyed directories mutated in place
    # (a gem home) — the store's layout, but no publication and no marker.
    #
    # And **tool caches**: one directory per tool-mediated ecosystem's tool
    # (bundler, brew, pip) that dev hands to the tool as its download cache.
    # dev owns the location — under the data root, so host, container and
    # cold run see one cache — and the tool owns the contents: dev never
    # reads or writes inside, and reclaims a tool cache only whole. A tool
    # given a cache here must be safe under concurrent writers (two
    # checkouts installing at once); the tools dev hands caches to are.
    #
    # Implementations: LocalStore (a directory tree under the data root).
    # A remote backend (a CI cache, an OCI registry) would implement this
    # same interface.
    class ArtifactStore
      extend T::Sig
      extend T::Helpers
      abstract!

      # Raised by {#publish_tree} when the block hands back a directory that
      # is not inside the staging dir it was given.
      class PublishOutsideStagingError < StandardError; end

      # Raised by {#publish_tree} when, the publish done, the key's path
      # does not read back as its tree: what is there is not a publication
      # of the version and could not be replaced — another identity's
      # directory, a stale one this process cannot remove (dev#963).
      class TreeNotPublishedError < StandardError; end

      # The published tree for a key, or nil when none (or only a partial
      # one) exists. Finding a tree is using it: the tree's last use moves
      # to now, and a store serving a job leases the tree to the job.
      #
      # @param key [TreeKey]
      # @return [Pathname, nil]
      sig { abstract.params(key: TreeKey).returns(T.nilable(Pathname)) }
      def tree(key); end

      # Every published tree in the store, whatever base or integration
      # placed it, with its last use and the jobs holding it.
      #
      # @return [Array<PublishedTree>] unordered
      sig { abstract.returns(T::Array[PublishedTree]) }
      def trees; end

      # Drop one holder's leases from every tree. A job's trailing gc
      # releases what the job held.
      #
      # @param holder [String] as in {TreeLease#holder}
      # @return [Integer] how many leases were released
      sig { abstract.params(holder: String).returns(Integer) }
      def release_leases(holder); end

      # Where the key's tree is — or would be — published. For mount sources
      # and build contexts, which name the path before anything is installed.
      #
      # @param key [TreeKey]
      # @return [Pathname]
      sig { abstract.params(key: TreeKey).returns(Pathname) }
      def tree_path(key); end

      # Build and publish a tree. Yields a fresh staging directory; the block
      # builds there and returns the directory to publish (the staging dir
      # itself or a subdirectory of it). The store stamps the marker and
      # publishes atomically. If another publisher won meanwhile, the existing
      # tree stands and is returned. Whatever else sits at the key's path —
      # a half-written tree, one whose marker names another version — is
      # not a publication: it is removed and the fresh tree takes the path.
      # The call ends with the path reading back as the key's tree ({#tree})
      # or raises. Staging never survives the call.
      #
      # @param key [TreeKey]
      # @yieldparam staging [Pathname] an empty directory on the destination's filesystem
      # @yieldreturn [Pathname] the finished directory to publish
      # @return [Pathname] the published tree
      # @raise [PublishOutsideStagingError] when the block returns a path outside staging
      # @raise [TreeNotPublishedError] when the path does not read back as
      #   the key's tree once the publish is done
      sig do
        abstract
          .params(key: TreeKey, blk: T.proc.params(staging: Pathname).returns(Pathname))
          .returns(Pathname)
      end
      def publish_tree(key, &blk); end

      # Build a tree in place, for artifacts whose build bakes the destination
      # path into the result (a compiled Ruby's rpath) and so cannot be built
      # in staging and renamed. Yields the tree's final path, empty; the
      # marker lands only after the block returns, so a failed build reads as
      # unpublished and the next call starts clean. Single-writer by nature —
      # a published tree is still never rebuilt.
      #
      # @param key [TreeKey]
      # @yieldparam dir [Pathname] the tree's final path, created empty
      # @return [Pathname] the published tree
      sig { abstract.params(key: TreeKey, blk: T.proc.params(dir: Pathname).void).returns(Pathname) }
      def build_tree(key, &blk); end

      # A platform-keyed directory the caller mutates in place over time (a
      # gem home, a venv): laid out like a tree, but created on first use and
      # never published or found by marker. For state that must outlive a
      # container's writable layer yet is not a versioned artifact.
      #
      # @param key [TreeKey]
      # @return [Pathname] the directory, existing
      sig { abstract.params(key: TreeKey).returns(Pathname) }
      def workdir(key); end

      # Every version published under a base (for a platform), by name.
      #
      # @param base [String] the configured base, as in {TreeKey#base}
      # @param platform [String, nil] as in {TreeKey#platform}
      # @return [Array<String>] version names, unordered
      sig { abstract.params(base: String, platform: T.nilable(String)).returns(T::Array[String]) }
      def tree_versions(base, platform: nil); end

      # Delete one published tree. No-op when absent.
      #
      # @param key [TreeKey]
      # @return [void]
      sig { abstract.params(key: TreeKey).void }
      def remove_tree(key); end

      # Delete the staging directories, anywhere in the store, last written
      # before the cutoff: a publisher still extracting writes as it goes,
      # one that died does not.
      #
      # @param before [Time] the cutoff
      # @return [Array<Pathname>] what was removed
      sig { abstract.params(before: Time).returns(T::Array[Pathname]) }
      def remove_stale_staging(before:); end

      # The blob for a key, or nil when absent.
      #
      # @param key [String]
      # @return [Pathname, nil]
      sig { abstract.params(key: String).returns(T.nilable(Pathname)) }
      def blob(key); end

      # Where the key's blob is — or would be.
      #
      # @param key [String]
      # @return [Pathname]
      sig { abstract.params(key: String).returns(Pathname) }
      def blob_path(key); end

      # Store a blob, taking ownership of the file (it is moved, not copied).
      #
      # @param key [String]
      # @param file [File] open handle to the source
      # @return [void]
      sig { abstract.params(key: String, file: File).void }
      def put_blob(key, file); end

      # The cache directory for a tool, existing: the tool fetches into it
      # and reads back from it; dev only names it.
      #
      # @param name [String] the tool ("bundler", "brew", "pip")
      # @return [Pathname]
      sig { abstract.params(name: String).returns(Pathname) }
      def tool_cache(name); end

      # The tools that have a cache here.
      #
      # @return [Array<String>] tool names, sorted
      sig { abstract.returns(T::Array[String]) }
      def tool_caches; end

      # Drop a tool's cache whole. Deleting it costs the tool one re-fetch,
      # never correctness.
      #
      # @param name [String] the tool
      # @return [void]
      sig { abstract.params(name: String).void }
      def remove_tool_cache(name); end
    end
  end
end
