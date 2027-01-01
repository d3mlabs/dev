# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "lock_dir"

module Dev
  module Plan
    # The lock on one checkout's shared `.git` (dev#1368; plans#139): a
    # pass holds it for each write it makes there — the base fetch and
    # the `worktree add`, the push's fetch, the rework's — and a pass of
    # any plan on the same checkout waits for it, so two passes never
    # race `refs/remotes/origin/<branch>` and lose one to `cannot lock
    # ref`. Keyed by the checkout's `owner/repo`, the file
    # `<owner>--<repo>.lock` under the repository locks' dir
    # (`IssueLocks.repos_dir`), held by the same `flock` as the node and
    # tick locks and swept by the same prune. Never held across the
    # agent's run: it covers the git write alone.
    class RepositoryLock
      extend T::Sig

      # @return [String] the checkout's `owner/repo`
      sig { returns(String) }
      attr_reader :owner_repo

      # @param locks [LockDir] the repository locks' dir
      # @param owner_repo [String] the checkout's `owner/repo`
      # @param waiting [Proc, nil] told the lock's path once before a wait on another process; nil says nothing
      sig { params(locks: LockDir, owner_repo: String, waiting: T.nilable(LockDir::Waiting)).void }
      def initialize(locks:, owner_repo:, waiting: nil)
        @locks = locks
        @owner_repo = owner_repo
        @waiting = waiting
      end

      # @return [Pathname] `<dir>/<owner>--<repo>.lock`
      sig { returns(Pathname) }
      def path
        @locks.path(name)
      end

      # Hold the checkout's lock for the block — one write to the shared
      # `.git`: taken at once when free; when another pass holds it, the
      # waiting proc is told the path once and the take blocks until that
      # pass lets go. Let go as the block ends, however it ends.
      #
      # @yieldreturn [Object] what the block answers
      # @return [Object] the block's answer
      sig { type_parameters(:R).params(block: T.proc.returns(T.type_parameter(:R))).returns(T.type_parameter(:R)) }
      def hold(&block)
        @locks.hold(name, waiting: @waiting, &block)
      end

      private

      # @return [String] `<owner>--<repo>`, the lock file's stem
      sig { returns(String) }
      def name
        @owner_repo.gsub("/", "--")
      end
    end
  end
end
