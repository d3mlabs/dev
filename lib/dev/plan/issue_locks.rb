# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "issue_ref"
require_relative "lock_dir"
require_relative "state_home"

module Dev
  module Plan
    # The locks local drivers converge on, keyed by issue ref (dev#1153;
    # plans#139): one file per issue under a directory of the state
    # home, named `<owner>--<repo>--<n>.lock`, held by a `flock`
    # (`LockDir`). Two directories hold two kinds of lock, one instance
    # each: the node locks under `plan-locks`, a node's held for its
    # pass's life (`acquire`, non-blocking — a node another driver holds
    # is read as running); the tick locks under `plan-ticks`, a plan's
    # held for one pass of a driver of it (`hold`, blocking — a second
    # driver of the plan on this machine waits for the pass to end). Two
    # directories, since a leaf built alone is the plan its pass stands
    # on: one file would have the pass's tick lock refuse the node's own.
    # A third directory, `plan-repos`, holds the repository locks
    # (`RepositoryLock`, dev#1368), keyed by checkout rather than issue.
    #
    # The files outlive their holders; a driver that starts prunes the
    # released ones (dev#1196, `prune`).
    class IssueLocks
      extend T::Sig

      # Where the node locks live under the state home (`StateHome`).
      NODES_DIR_NAME = "plan-locks"
      # Where the tick locks live, beside them.
      TICKS_DIR_NAME = "plan-ticks"
      # Where the repository locks live, beside both.
      REPOS_DIR_NAME = "plan-repos"
      # What a driver sets on a pass it starts: the number of the lock's
      # descriptor the pass inherits, so the pass holds its node as long
      # as it runs, with or without its driver (dev#1222), and so it can
      # keep the descriptor from its own children (`keep_inherited`).
      FD_ENV = "DEV_PLAN_LOCK_FD"

      # @param dir [Pathname] where the locks live
      sig { params(dir: Pathname).void }
      def initialize(dir:)
        @locks = T.let(LockDir.new(dir:), LockDir)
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

        # @param env [Hash{String => String, nil}]
        # @return [Pathname] `$XDG_STATE_HOME/dev/plan-repos`, the repository locks' dir
        sig { params(env: T::Hash[String, T.nilable(String)]).returns(Pathname) }
        def repos_dir(env:)
          StateHome.dir(env:) / REPOS_DIR_NAME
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

      # @return [Pathname] where the locks live
      sig { returns(Pathname) }
      def dir
        @locks.dir
      end

      # @param ref [IssueRef]
      # @return [Pathname] `<dir>/<owner>--<repo>--<n>.lock`
      sig { params(ref: IssueRef).returns(Pathname) }
      def path(ref)
        @locks.path(name_of(ref))
      end

      # Take the issue's lock, non-blocking.
      #
      # @param ref [IssueRef]
      # @return [File, nil] the held lock; nil when another process holds it
      sig { params(ref: IssueRef).returns(T.nilable(File)) }
      def acquire(ref)
        @locks.take(name_of(ref))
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
          .params(ref: IssueRef, waiting: T.nilable(LockDir::Waiting), block: T.proc.returns(T.type_parameter(:R)))
          .returns(T.type_parameter(:R))
      end
      def hold(ref, waiting: nil, &block)
        @locks.hold(name_of(ref), waiting:, &block)
      end

      # Remove every lock file no process holds; a file another driver
      # holds stays (`LockDir#prune`).
      #
      # @return [Array<Pathname>] the files removed
      sig { returns(T::Array[Pathname]) }
      def prune
        @locks.prune
      end

      private

      # @param ref [IssueRef]
      # @return [String] `<owner>--<repo>--<n>`, the lock file's stem
      sig { params(ref: IssueRef).returns(String) }
      def name_of(ref)
        "#{ref.owner_repo.gsub("/", "--")}--#{ref.number}"
      end
    end
  end
end
