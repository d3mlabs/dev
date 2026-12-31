# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require_relative "issue_ref"
require_relative "state_home"

module Dev
  module Plan
    # The locks local drivers converge on, keyed by issue ref (dev#1153;
    # plans#139): one file per issue under a directory of the state
    # home, named `<owner>--<repo>--<n>.lock`, held by a `flock`. Two
    # directories hold two kinds of lock, one instance each: the node
    # locks under `plan-locks`, a node's held for its pass's life
    # (`acquire`, non-blocking — a node another driver holds is read as
    # running); the tick locks under `plan-ticks`, a plan's held for one
    # pass of a driver of it (`hold`, blocking — a second driver of the
    # plan on this machine waits for the pass to end). Two directories,
    # since a leaf built alone is the plan its pass stands on: one file
    # would have the pass's tick lock refuse the node's own.
    #
    # The file outlives the holder — a `flock` is on the open file, not
    # the path — so a directory fills with one file per issue ever
    # locked here; a driver that starts prunes the released ones
    # (dev#1196): a file is removed only under a lock the sweep itself
    # took, so a held one is never touched.
    class IssueLocks
      extend T::Sig

      # Where the node locks live under the state home (`StateHome`).
      NODES_DIR_NAME = "plan-locks"
      # Where the tick locks live, beside them.
      TICKS_DIR_NAME = "plan-ticks"
      SUFFIX = ".lock"
      # What a driver sets on a pass it starts: the number of the lock's
      # descriptor the pass inherits, so the pass holds its node as long
      # as it runs, with or without its driver (dev#1222), and so it can
      # keep the descriptor from its own children (`keep_inherited`).
      FD_ENV = "DEV_PLAN_LOCK_FD"
      # Told the lock's path once, before a `hold` waits on another process.
      Waiting = T.type_alias { T.proc.params(path: Pathname).void }

      sig { returns(Pathname) }
      attr_reader :dir

      # @param dir [Pathname] where the locks live
      sig { params(dir: Pathname).void }
      def initialize(dir:)
        @dir = dir
      end

      class << self
        extend T::Sig

        # @param env [Hash{String => String, nil}]
        # @return [Pathname] `$XDG_STATE_HOME/dev/plan-locks`, the node locks' dir
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(Pathname) }
        def nodes_dir(env:)
          StateHome.dir(env:) / NODES_DIR_NAME
        end

        # @param env [Hash{String => String, nil}]
        # @return [Pathname] `$XDG_STATE_HOME/dev/plan-ticks`, the tick locks' dir
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(Pathname) }
        def ticks_dir(env:)
          StateHome.dir(env:) / TICKS_DIR_NAME
        end

        # Keep the node lock a driver handed this process with this
        # process alone: the descriptor `FD_ENV` names is marked
        # close-on-exec, so the agent, git and every other child of the
        # pass start without it, and the lock lets go when the pass ends
        # — not when its last descendant does. A `flock` is held by
        # every open descriptor of the file; closing on exec is what
        # keeps it one.
        #
        # @param env [Hash{String => String, nil}] the process environment
        # @return [Boolean] whether a descriptor was named and kept
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(T::Boolean) }
        def keep_inherited(env:)
          named = env[FD_ENV]
          return false if named.nil? || !named.match?(/\A\d+\z/)

          # Sorbet's IO.for_fd signature predates `autoclose:`; the IO is
          # a handle on a descriptor this process keeps, never closed here.
          T.unsafe(IO).for_fd(named.to_i, autoclose: false).close_on_exec = true
          true
        rescue Errno::EBADF
          false
        end
      end

      # @param ref [IssueRef]
      # @return [Pathname] `<dir>/<owner>--<repo>--<n>.lock`
      sig { params(ref: IssueRef).returns(Pathname) }
      def path(ref)
        @dir / "#{ref.owner_repo.gsub("/", "--")}--#{ref.number}#{SUFFIX}"
      end

      # Take the issue's lock, non-blocking.
      #
      # @param ref [IssueRef]
      # @return [File, nil] the held lock; nil when another process holds it
      sig { params(ref: IssueRef).returns(T.nilable(File)) }
      def acquire(ref)
        FileUtils.mkdir_p(@dir)
        take(path(ref))
      end

      # Hold the issue's lock for the block — a pass of the plan
      # (plans#139): taken at once when free; when another process holds
      # it, `waiting` is told the lock's path once and the take blocks
      # until that process lets go. Let go as the block ends, however it
      # ends.
      #
      # @param ref [IssueRef]
      # @param waiting [Proc, nil] told the lock's path once before a wait; nil says nothing
      # @yieldreturn [Object] what the block answers
      # @return [Object] the block's answer
      sig do
        type_parameters(:R)
          .params(ref: IssueRef, waiting: T.nilable(Waiting), block: T.proc.returns(T.type_parameter(:R)))
          .returns(T.type_parameter(:R))
      end
      def hold(ref, waiting: nil, &block)
        FileUtils.mkdir_p(@dir)
        held = take(path(ref)) || wait_for(path(ref), waiting)
        begin
          yield
        ensure
          held.close
        end
      end

      # Remove every lock file no process holds. Each is taken first,
      # non-blocking, and removed only under the lock the sweep got: a
      # file another driver holds refuses the lock and stays. A driver
      # about to open a file the sweep removes gets a fresh inode and a
      # lock nobody contends — the state before any driver ran the node.
      #
      # @return [Array<Pathname>] the files removed
      sig { returns(T::Array[Pathname]) }
      def prune
        return [] unless @dir.directory?

        @dir.children.select { |path| path.file? && path.extname == SUFFIX }.select do |path|
          lock = take(path)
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
      def take(path)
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
