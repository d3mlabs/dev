# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../lifecycle/git"

module Dev
  module Plan
    # The tree one node's pass works in: a git worktree of the node repo
    # that `NodeCheckout#prepare` added for it, stood on the node's bases
    # with the node's branch cut there. The pass's cwd for the agent, the
    # sweep, the commit and the push — its own tree, never the driver's or
    # the operator's (dev#1143). Every call goes through Lifecycle::Git
    # over the worktree; tests run it against real repositories.
    class NodeWorktree
      extend T::Sig

      # The tree has changes (tracked or untracked) the pass would sweep
      # into its commit; a pass starts from a clean tree only — and a
      # fresh worktree is one by construction, so this names what put it
      # otherwise.
      class DirtyTreeError < RuntimeError; end

      REMOTE = "origin"
      # A gitlink (a nested checkout such as `.ai-flow`) in the sweep's raw
      # diff: `:000000 160000 …` for an added one.
      GITLINK_MODE = "160000"

      # Where the pass stood the worktree, read back once it is there.
      class Base < T::Struct
        # @return [String] the branch the PR targets
        const :branch, String
        # @return [String] the commit the pass stands on
        const :sha, String
        # @return [Array<String>] the bases stacked, in order
        const :stacked, T::Array[String]
        # @return [Array<String>] the bases no longer on the remote (merged
        #   and deleted), stood on through the default branch
        const :gone, T::Array[String]
        # @return [String] the repo's default branch: where a base's work
        #   is once the base has merged
        const :default_branch, String
      end

      # @return [String] the node's branch, checked out here
      sig { returns(String) }
      attr_reader :branch

      # @return [Base] where the worktree stands
      sig { returns(Base) }
      attr_reader :base

      # @param git [Dev::Lifecycle::Git] over the worktree
      # @param branch [String] the node's branch
      # @param base [Base] where the worktree stands
      sig { params(git: Dev::Lifecycle::Git, branch: String, base: Base).void }
      def initialize(git:, branch:, base:)
        @git = git
        @branch = branch
        @base = base
      end

      # @return [Pathname] the worktree
      sig { returns(Pathname) }
      def path
        @git.root
      end

      # @return [void]
      # @raise [DirtyTreeError]
      sig { void }
      def ensure_clean!
        status = @git.capture(%w[status --porcelain]).strip
        return if status.empty?

        raise DirtyTreeError, "#{path} has uncommitted changes — a pass starts from a clean tree:\n#{status}"
      end

      # Stage everything the agent left — additions, edits, deletions —
      # except a nested checkout's gitlink, which the sweep would otherwise
      # record as a submodule pointer.
      #
      # @return [Boolean] whether anything is staged
      sig { returns(T::Boolean) }
      def stage_changes
        @git.capture(%w[add -A])
        added_gitlinks.each { |gitlink| @git.capture(["reset", "-q", "--", gitlink]) }
        !@git.succeeds?(%w[diff --cached --quiet])
      end

      # @param message [String]
      # @return [String] the commit's sha, read back
      sig { params(message: String).returns(String) }
      def commit(message)
        @git.capture(["commit", "-q", "-m", message], env: Dev::Lifecycle::Git::DEV_IDENTITY_ENV)
        @git.capture(%w[rev-parse HEAD]).strip
      end

      # Push the branch, replacing a previous pass's head but never one
      # that moved since this pass fetched it.
      #
      # @return [void]
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a refused push
      sig { void }
      def push
        if on_origin?(branch)
          @git.capture(["fetch", "-q", REMOTE, "+refs/heads/#{branch}:refs/remotes/#{REMOTE}/#{branch}"])
        end
        @git.capture(["push", "--force-with-lease", REMOTE, branch])
      end

      # The branch the PR targets, asked of origin now rather than when
      # the worktree was stood: a pass runs for an hour, and a base whose
      # PR merged meanwhile is a branch GitHub has deleted — a PR opened
      # on it is refused. Its work is on the default branch by then.
      #
      # @return [String] the base, or the default branch once the base is gone
      sig { returns(String) }
      def pull_request_base
        base.branch == base.default_branch || on_origin?(base.branch) ? base.branch : base.default_branch
      end

      private

      # @param name [String] a branch
      # @return [Boolean] whether origin has it
      sig { params(name: String).returns(T::Boolean) }
      def on_origin?(name)
        !@git.capture(["ls-remote", "--heads", REMOTE, name]).strip.empty?
      end

      # @return [Array<String>] paths staged as new gitlinks
      sig { returns(T::Array[String]) }
      def added_gitlinks
        @git.capture(%w[diff --cached --raw --diff-filter=A]).each_line.filter_map do |line|
          meta, gitlink = line.chomp.split("\t", 2)
          next if meta.nil? || gitlink.nil?

          gitlink if meta.split(" ")[1] == GITLINK_MODE
        end
      end
    end
  end
end
