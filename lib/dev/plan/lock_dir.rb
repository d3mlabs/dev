# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"

module Dev
  module Plan
    # A directory of lock files, one per name, each held by a `flock`:
    # the mechanics every lock of a local driver or pass shares
    # (dev#1153; plans#139). What a name stands for — an issue for
    # `IssueLocks`, a checkout for `RepositoryLock` — is the keyed
    # class's; this one knows a path, a take and a wait.
    #
    # The file outlives the holder — a `flock` is on the open file, not
    # the path — so a directory fills with one file per name ever locked
    # here; a driver that starts prunes the released ones (dev#1196): a
    # file is removed only under a lock the sweep itself took, so a held
    # one is never touched.
    class LockDir
      extend T::Sig

      SUFFIX = ".lock"
      # Told the lock's path once, before a `hold` waits on another process.
      Waiting = T.type_alias { T.proc.params(path: Pathname).void }

      sig { returns(Pathname) }
      attr_reader :dir

      # @param dir [Pathname] where the locks live
      sig { params(dir: Pathname).void }
      def initialize(dir:)
        @dir = dir
      end

      # @param name [String] a lock's name, the file's stem
      # @return [Pathname] `<dir>/<name>.lock`
      sig { params(name: String).returns(Pathname) }
      def path(name)
        @dir / "#{name}#{SUFFIX}"
      end

      # Take the named lock, non-blocking.
      #
      # @param name [String]
      # @return [File, nil] the held lock; nil when another process holds it
      sig { params(name: String).returns(T.nilable(File)) }
      def take(name)
        FileUtils.mkdir_p(@dir)
        open_locked(path(name))
      end

      # Hold the named lock for the block: taken at once when free; when
      # another process holds it, `waiting` is told the lock's path once
      # and the take blocks until that process lets go. Let go as the
      # block ends, however it ends.
      #
      # @param name [String]
      # @param waiting [Proc, nil] told the lock's path once before a wait; nil says nothing
      # @yieldreturn [Object] what the block answers
      # @return [Object] the block's answer
      sig do
        type_parameters(:R)
          .params(name: String, waiting: T.nilable(Waiting), block: T.proc.returns(T.type_parameter(:R)))
          .returns(T.type_parameter(:R))
      end
      def hold(name, waiting: nil, &block)
        FileUtils.mkdir_p(@dir)
        held = open_locked(path(name)) || wait_for(path(name), waiting)
        begin
          yield
        ensure
          held.close
        end
      end

      # Remove every lock file no process holds. Each is taken first,
      # non-blocking, and removed only under the lock the sweep got: a
      # file another process holds refuses the lock and stays. A holder
      # about to open a file the sweep removes gets a fresh inode and a
      # lock nobody contends — the state before anything was locked here.
      #
      # @return [Array<Pathname>] the files removed
      sig { returns(T::Array[Pathname]) }
      def prune
        return [] unless @dir.directory?

        @dir.children.select { |path| path.file? && path.extname == SUFFIX }.select do |path|
          lock = open_locked(path)
          next false if lock.nil?

          begin
            FileUtils.rm_f(path)
          ensure
            lock.close
          end
          !path.exist?
        end
      end

      private

      # @param path [Pathname] a lock file, created when absent
      # @return [File, nil] the file with its lock held; nil when another process holds it
      sig { params(path: Pathname).returns(T.nilable(File)) }
      def open_locked(path)
        file = File.open(path, File::RDWR | File::CREAT, 0o644)
        return file if file.flock(File::LOCK_EX | File::LOCK_NB)

        file.close
        nil
      end

      # Block until the lock at the path is this process's. A sweep may
      # remove the file while the wait lasts — it takes a lock nobody
      # holds, and a waiter holds nothing — so a lock got on a file the
      # path no longer names is let go and the path opened afresh: the
      # lock held is the path's, the one the next holder contends.
      #
      # @param path [Pathname] a lock file, created when absent
      # @param waiting [Proc, nil] told the path once, before the wait
      # @return [File] the file with its lock held
      sig { params(path: Pathname, waiting: T.nilable(Waiting)).returns(File) }
      def wait_for(path, waiting)
        waiting&.call(path)
        loop do
          file = File.open(path, File::RDWR | File::CREAT, 0o644)
          file.flock(File::LOCK_EX)
          return file if path.exist? && path.stat.ino == file.stat.ino

          file.close
        end
      end
    end
  end
end
