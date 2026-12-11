# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "securerandom"
require_relative "../actions_job_context"
require_relative "../data_root"
require_relative "artifact_store"

module Dev
  module Deps
    # The ArtifactStore backed by a directory tree under the data root.
    #
    # Layout (unchanged from before the store existed, so every tree already
    # on a machine stays addressable):
    #
    #   <base>/<version>/…                 tree, `base` re-rooted by DataRoot
    #   <base>/<platform>/<version>/…      platform-keyed tree
    #   <base>/.staging-<pid>-<rand>/      a publish in progress
    #   <root>/cache/<key>                 blob
    #
    # Publishing is a same-filesystem rename of a staging dir built beside
    # the versions: atomic, so a reader never sees a tree without its marker,
    # and crash-safe, so a killed publisher only ever leaves orphan staging.
    #
    # A version directory is known by its marker: a `.dev-*` file naming the
    # version, which is how an enumeration tells a tree from the platform
    # level above it, a workdir, or a half-extracted directory. The marker's
    # mtime is the tree's last use; a job's lease is a `.dev-lease-<holder>`
    # file beside it. Both are group-writable, so every user of a shared
    # data root records its use on the same file.
    class LocalStore < ArtifactStore
      extend T::Sig

      STAGING_PREFIX = ".staging-"
      BLOB_DIR = "cache"
      TOOL_CACHES_DIR = "tool-caches"

      # Every `.dev-*` file is a marker or a lease; nothing else in a tree
      # carries the prefix.
      MARKER_PREFIX = ".dev-"

      # Deep enough for `<integration>/<owner>/<repo>/<platform>/<version>`
      # under the data root.
      MAX_TREE_DEPTH = 6

      # Directories under the data root that hold no trees: the blobs, the
      # tool caches, and the lifecycle store's build artifacts.
      TREELESS_DIRS = T.let([BLOB_DIR, TOOL_CACHES_DIR, "artifacts"].freeze, T::Array[String])

      SHARED_FILE_MODE = 0o664

      # @param data_root [String] where "~/.dev" bases re-root (tests use a tmpdir)
      # @param job [Dev::ActionsJob, nil] the job this store serves, which
      #   holds a lease on every tree it binds; nil outside a job
      sig { params(data_root: String, job: T.nilable(Dev::ActionsJob)).void }
      def initialize(data_root: Dev::DataRoot.path, job: Dev::ActionsJobContext.job)
        super()
        @data_root = data_root
        @job = job
      end

      sig { override.params(key: TreeKey).returns(T.nilable(Pathname)) }
      def tree(key)
        path = tree_path(key)
        marker = path / key.marker
        return nil unless marker.file? && marker.read.strip == key.version

        note_use(path, marker)
        path
      end

      sig { override.returns(T::Array[PublishedTree]) }
      def trees
        found = T.let([], T::Array[PublishedTree])
        each_directory(Pathname(@data_root), 0) do |dir|
          marker = marker_in(dir)
          next true if marker.nil?

          found << published_tree(dir, marker)
          false
        end
        found
      end

      sig { override.params(holder: String).returns(Integer) }
      def release_leases(holder)
        trees.sum do |tree|
          lease = tree.path / "#{TreeLease::PREFIX}#{holder}"
          next 0 unless lease.file?

          lease.delete
          1
        end
      end

      sig { override.params(key: TreeKey).returns(Pathname) }
      def tree_path(key)
        base_path(key.base, key.platform) / key.version
      end

      sig do
        override
          .params(key: TreeKey, blk: T.proc.params(staging: Pathname).returns(Pathname))
          .returns(Pathname)
      end
      def publish_tree(key, &blk)
        destination = tree_path(key)
        staging = new_staging_dir(base_path(key.base, key.platform))
        staging.mkpath
        begin
          built = blk.call(staging)
          unless inside?(built, staging)
            raise PublishOutsideStagingError, "#{built} is not inside the staging dir #{staging}"
          end

          write_marker(built / key.marker, key.version)
          sweep_stale(key, destination)
          rename_into_place(built, destination)
          # The readback binds the tree: its marker is touched, its lease written.
          tree(key) || raise(TreeNotPublishedError, not_published_message(key, destination))
        ensure
          FileUtils.rm_rf(staging)
        end
      end

      sig { override.params(key: TreeKey, blk: T.proc.params(dir: Pathname).void).returns(Pathname) }
      def build_tree(key, &blk)
        published = tree(key)
        return published if published

        dir = tree_path(key)
        FileUtils.rm_rf(dir)
        dir.mkpath
        blk.call(dir)
        write_marker(dir / key.marker, key.version)
        note_use(dir, dir / key.marker)
        dir
      end

      sig { override.params(key: TreeKey).returns(Pathname) }
      def workdir(key)
        dir = tree_path(key)
        dir.mkpath
        dir
      end

      sig { override.params(base: String, platform: T.nilable(String)).returns(T::Array[String]) }
      def tree_versions(base, platform: nil)
        dir = base_path(base, platform)
        return [] unless dir.directory?

        dir.children.select { |child| child.directory? && !staging?(child) }.map { |child| child.basename.to_s }
      end

      sig { override.params(key: TreeKey).void }
      def remove_tree(key)
        FileUtils.rm_rf(tree_path(key))
      end

      sig { override.params(before: Time).returns(T::Array[Pathname]) }
      def remove_stale_staging(before:)
        stale = T.let([], T::Array[Pathname])
        each_directory(Pathname(@data_root), 0) do |dir|
          next false if marker_in(dir)
          next true unless staging?(dir)

          stale << dir if dir.mtime < before
          false
        end
        stale.each { |dir| FileUtils.rm_rf(dir) }
      end

      sig { override.params(key: String).returns(T.nilable(Pathname)) }
      def blob(key)
        path = blob_path(key)
        path.file? ? path : nil
      end

      sig { override.params(key: String).returns(Pathname) }
      def blob_path(key)
        Pathname(@data_root) / BLOB_DIR / key
      end

      sig { override.params(key: String, file: File).void }
      def put_blob(key, file)
        destination = blob_path(key)
        destination.dirname.mkpath
        FileUtils.mv(file.path, destination)
      end

      sig { override.params(name: String).returns(Pathname) }
      def tool_cache(name)
        dir = tool_caches_root / name
        dir.mkpath
        dir
      end

      sig { override.returns(T::Array[String]) }
      def tool_caches
        return [] unless tool_caches_root.directory?

        tool_caches_root.children.select(&:directory?).map { |child| child.basename.to_s }.sort
      end

      sig { override.params(name: String).void }
      def remove_tool_cache(name)
        FileUtils.rm_rf(tool_caches_root / name)
      end

      private

      # @return [Pathname] the directory holding every tool's cache
      sig { returns(Pathname) }
      def tool_caches_root
        Pathname(@data_root) / TOOL_CACHES_DIR
      end

      # The on-disk directory holding a base's versions.
      #
      # @param base [String] configured base
      # @param platform [String, nil]
      # @return [Pathname]
      sig { params(base: String, platform: T.nilable(String)).returns(Pathname) }
      def base_path(base, platform)
        path = Pathname(Dev::DataRoot.expand(base, root: @data_root))
        platform ? path / platform : path
      end

      # Visit every directory under dir, to MAX_TREE_DEPTH, in the order
      # the filesystem lists them. The block says whether to descend into
      # the directory it was given. Symlinks are not followed; the blob and
      # tool caches are skipped at the top.
      #
      # @param dir [Pathname]
      # @param depth [Integer] dir's depth under the data root
      # @yieldparam child [Pathname] a directory
      # @yieldreturn [Boolean] whether to descend into it
      # @return [void]
      sig { params(dir: Pathname, depth: Integer, blk: T.proc.params(child: Pathname).returns(T::Boolean)).void }
      def each_directory(dir, depth, &blk)
        return unless dir.directory?

        dir.children.each do |child|
          next unless child.directory? && !child.symlink?
          next if depth.zero? && TREELESS_DIRS.include?(child.basename.to_s)
          next unless blk.call(child)

          each_directory(child, depth + 1, &blk) if depth + 1 < MAX_TREE_DEPTH
        end
      rescue SystemCallError
        # A directory another user made unreadable holds nothing of ours to list.
      end

      # The marker that makes dir a published tree: a `.dev-*` file, not a
      # lease, whose content is dir's name.
      #
      # @param dir [Pathname]
      # @return [Pathname, nil]
      sig { params(dir: Pathname).returns(T.nilable(Pathname)) }
      def marker_in(dir)
        version = dir.basename.to_s
        dir.children.find do |child|
          name = child.basename.to_s
          name.start_with?(MARKER_PREFIX) && !name.start_with?(TreeLease::PREFIX) && child.file? && child.read.strip == version
        end
      rescue SystemCallError
        nil
      end

      # @param dir [Pathname] a version directory
      # @param marker [Pathname] its marker
      # @return [PublishedTree]
      sig { params(dir: Pathname, marker: Pathname).returns(PublishedTree) }
      def published_tree(dir, marker)
        # The key names the base as integrations do, under HOME_ROOT, so
        # tree_path(key) is dir again whatever the data root is.
        base = "#{Dev::DataRoot::HOME_ROOT}/#{dir.dirname.relative_path_from(Pathname(@data_root))}"
        key = TreeKey.new(base:, version: dir.basename.to_s, marker: marker.basename.to_s)
        PublishedTree.new(key:, path: dir, last_used_at: marker.mtime, leases: leases_in(dir))
      end

      # @param dir [Pathname] a version directory
      # @return [Array<TreeLease>]
      sig { params(dir: Pathname).returns(T::Array[TreeLease]) }
      def leases_in(dir)
        dir.children.select { |child| child.file? && child.basename.to_s.start_with?(TreeLease::PREFIX) }.map do |lease|
          TreeLease.new(holder: lease.basename.to_s.delete_prefix(TreeLease::PREFIX), path: lease, held_at: lease.mtime)
        end
      end

      # Record that the tree at path is in use now: its marker's mtime
      # moves to now, and the job this store serves, if any, takes a lease.
      # A marker another user owns without group write cannot be touched;
      # the tree then reads as last used at its publish, which the next
      # publish corrects.
      #
      # @param path [Pathname] the tree
      # @param marker [Pathname] its marker
      # @return [void]
      sig { params(path: Pathname, marker: Pathname).void }
      def note_use(path, marker)
        # nil times mean "now" to the OS, which any writer of the file may
        # set; explicit times are the owner's alone (and untyped in the RBI).
        T.unsafe(File).utime(nil, nil, marker.to_s)
        job = @job
        write_shared(path / "#{TreeLease::PREFIX}#{job.lease_holder}", job.to_s) if job
      rescue SystemCallError
        nil
      end

      # @param marker [Pathname]
      # @param version [String]
      # @return [void]
      sig { params(marker: Pathname, version: String).void }
      def write_marker(marker, version)
        write_shared(marker, version)
      end

      # Write a file every user of the data root may touch or remove.
      #
      # @param file [Pathname]
      # @param content [String]
      # @return [void]
      sig { params(file: Pathname, content: String).void }
      def write_shared(file, content)
        file.write(content)
        file.chmod(SHARED_FILE_MODE)
      end

      # A unique staging dir beside the versions it will join.
      #
      # @param base_dir [Pathname]
      # @return [Pathname]
      sig { params(base_dir: Pathname).returns(Pathname) }
      def new_staging_dir(base_dir)
        base_dir / "#{STAGING_PREFIX}#{Process.pid}-#{SecureRandom.hex(4)}"
      end

      # @param path [Pathname]
      # @return [Boolean]
      sig { params(path: Pathname).returns(T::Boolean) }
      def staging?(path)
        path.directory? && path.basename.to_s.start_with?(STAGING_PREFIX)
      end

      # @param path [Pathname]
      # @param staging [Pathname]
      # @return [Boolean]
      sig { params(path: Pathname, staging: Pathname).returns(T::Boolean) }
      def inside?(path, staging)
        path == staging || path.to_s.start_with?("#{staging}/")
      end

      # Clear the way for the rename. A publication at the path (its marker
      # reads the version) is another publisher's finished tree and stands.
      # Anything else there — a half-written tree, a marker naming another
      # version — is not a tree the store ever hands out (#tree refuses
      # it), so it goes; left in place it would shadow every later publish
      # while reading as unpublished (dev#958). The removal is best-effort:
      # what this process cannot remove is not its to replace, and the
      # readback after the rename says so.
      #
      # @param key [TreeKey]
      # @param destination [Pathname]
      # @return [void]
      sig { params(key: TreeKey, destination: Pathname).void }
      def sweep_stale(key, destination)
        FileUtils.rm_rf(destination) unless tree(key)
      end

      # Renaming onto an existing version dir raises: either a concurrent
      # publisher finished first — first writer wins, ours is dropped by
      # the caller's staging cleanup — or the stale one at the path was not
      # ours to sweep. The readback in {#publish_tree} tells the two apart.
      # Linux reports the occupied path as ENOTEMPTY; macOS reports a
      # write-protected one as EACCES.
      #
      # @param built [Pathname]
      # @param destination [Pathname]
      # @return [void]
      sig { params(built: Pathname, destination: Pathname).void }
      def rename_into_place(built, destination)
        destination.dirname.mkpath
        File.rename(built.to_s, destination.to_s)
      rescue Errno::ENOTEMPTY, Errno::EEXIST, Errno::ENOTDIR, Errno::EISDIR, Errno::EACCES, Errno::EPERM
        nil
      end

      # @param key [TreeKey]
      # @param destination [Pathname]
      # @return [String]
      sig { params(key: TreeKey, destination: Pathname).returns(String) }
      def not_published_message(key, destination)
        "#{destination} does not read as #{key.version} once published: what is there carries no " \
          "#{key.marker} recording #{key.version} and was not this process's to replace — " \
          "check who owns it"
      end
    end
  end
end
