# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require_relative "issue_ref"
require_relative "state_home"

module Dev
  module Plan
    # The per-node locks local drivers converge on (dev#1153): one file
    # per node under `$XDG_STATE_HOME/dev/plan-locks`, named
    # `<owner>--<repo>--<n>.lock`, held by a `flock` for a pass's life.
    # The file outlives the pass — a `flock` is on the open file, not
    # the path — so a machine's locks dir fills with one file per node
    # ever run here; a driver that starts prunes the released ones
    # (dev#1196): a file is removed only under a lock the sweep itself
    # took, so a held one is never touched.
    class NodeLocks
      extend T::Sig

      # Where the locks live under the state home (`StateHome`).
      DIR_NAME = "plan-locks"
      SUFFIX = ".lock"
      # What a driver sets on a pass it starts: the number of the lock's
      # descriptor the pass inherits, so the pass holds its node as long
      # as it runs, with or without its driver (dev#1222), and so it can
      # keep the descriptor from its own children (`keep_inherited`).
      FD_ENV = "DEV_PLAN_LOCK_FD"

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
        # @return [Pathname] `$XDG_STATE_HOME/dev/plan-locks`
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(Pathname) }
        def default_dir(env:)
          StateHome.dir(env:) / DIR_NAME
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

      # Take the node's lock, non-blocking.
      #
      # @param ref [IssueRef]
      # @return [File, nil] the held lock; nil when another process holds it
      sig { params(ref: IssueRef).returns(T.nilable(File)) }
      def acquire(ref)
        FileUtils.mkdir_p(@dir)
        take(path(ref))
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
    end
  end
end
