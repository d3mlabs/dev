# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../lifecycle/git"
require_relative "rebase"
require_relative "repository_lock"

module Dev
  module Plan
    # The tree one node's pass works in: a git worktree of the node repo
    # that `NodeCheckout#prepare` added for it, stood on the node's bases
    # with the node's branch cut there — or that `prepare_rework` added on
    # the node's existing branch (dev#1333). The pass's cwd for the agent,
    # the sweep, the rebase, the commit and the push — its own tree, never
    # the driver's or the operator's (dev#1143). Every call goes through
    # Lifecycle::Git over the worktree; a fetch, which writes the
    # checkout's shared `.git`, runs under the repository lock (dev#1368).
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
      # The paths the App identity may not push (its token carries no
      # `workflows` permission): a pass under it withholds their diff
      # from the commit and leaves it as a patch for an operator (dev#1181).
      WORKFLOWS_DIR = ".github/workflows"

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
      # @param repository_lock [RepositoryLock] the checkout's lock, held for each fetch
      sig { params(git: Dev::Lifecycle::Git, branch: String, base: Base, repository_lock: RepositoryLock).void }
      def initialize(git:, branch:, base:, repository_lock:)
        @git = git
        @branch = branch
        @base = base
        @repository_lock = repository_lock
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
        staged?
      end

      # @return [Boolean] whether the index holds changes against HEAD —
      #   what a commit would record
      sig { returns(T::Boolean) }
      def staged?
        !@git.succeeds?(%w[diff --cached --quiet])
      end

      # Take the staged changes under `.github/workflows` out of the index
      # and hand them back as a patch (`git diff --cached --binary`, what
      # `git apply --index` reads). The working tree keeps the agent's
      # files: the commit records the index alone, and a kept worktree
      # still shows what was withheld.
      #
      # @return [String, nil] the patch; nil when nothing staged touches a workflow
      sig { returns(T.nilable(String)) }
      def withhold_workflows
        patch = @git.capture(["diff", "--cached", "--binary", "--", WORKFLOWS_DIR])
        return nil if patch.empty?

        @git.capture(["reset", "-q", "--", WORKFLOWS_DIR])
        patch
      end

      # Take the workflow changes the branch's head commit carries over a
      # base out of that commit and leave them in the working tree, as a
      # rework under the App identity does once its rebase applied
      # (dev#1339; ai-flow's shape, dev#1181): a rebased commit is new to
      # the remote, so one that touches `.github/workflows/**` is a push
      # the App cannot make — while the branch's previous head, which
      # carried the same change, was an operator's push or an applied
      # patch. The head is amended to the base's workflows, kept even when
      # nothing else remains in it, and the tree keeps the change for the
      # sweep to withhold again as this pass's patch. Meant for a head one
      # commit above `since`, as the rebase leaves it: an amend rewrites
      # the head commit alone.
      #
      # @param since [String] the base's head, as the rebase fetched it
      # @return [String, nil] the diff taken out of the commit (`git diff --binary`);
      #   nil when the head touches no workflow
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a reset or amend git refused
      sig { params(since: String).returns(T.nilable(String)) }
      def strip_workflows(since:)
        patch = @git.capture(["diff", "--binary", since, "HEAD", "--", WORKFLOWS_DIR])
        return nil if patch.empty?

        @git.capture(["reset", "-q", since, "--", WORKFLOWS_DIR])
        @git.capture(%w[commit -q --amend --no-edit --allow-empty], env: Dev::Lifecycle::Git::DEV_IDENTITY_ENV)
        patch
      end

      # Apply a patch to the index and the tree (`git apply --index`): what
      # `apply-workflows` lands on a PR's head (dev#1181).
      #
      # @param patch [String] a unified diff
      # @return [void]
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a patch that does not apply, git's account in the message
      sig { params(patch: String).void }
      def apply(patch)
        @git.capture(%w[apply --index -], stdin: patch)
      end

      # @param message [String]
      # @param allow_empty [Boolean] commit an empty index too — a pass whose
      #   every change was withheld still needs a head for its PR
      # @param identity [Hash{String => String}] the author and committer:
      #   dev's own unless told; `{}` commits as the operator, by their git config
      # @return [String] the commit's sha, read back
      sig { params(message: String, allow_empty: T::Boolean, identity: T::Hash[String, String]).returns(String) }
      def commit(message, allow_empty: false, identity: Dev::Lifecycle::Git::DEV_IDENTITY_ENV)
        argv = ["commit", "-q", "-m", message]
        argv << "--allow-empty" if allow_empty
        @git.capture(argv, env: identity)
        @git.capture(%w[rev-parse HEAD]).strip
      end

      # Push the branch, replacing a previous pass's head but never one
      # that moved since this pass fetched it. A rework (dev#1333) names
      # the head it fetched as the lease: a commit pushed there meanwhile
      # — a hand taking the branch — refuses the push, the rework's work
      # left in the worktree.
      #
      # @param lease [String, nil] the remote head the push replaces, when the
      #   pass knows it; nil leases against the remote as fetched now
      # @return [void]
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a refused push
      sig { params(lease: T.nilable(String)).void }
      def push(lease: nil)
        if lease
          @git.capture(["push", "--force-with-lease=#{branch}:#{lease}", REMOTE, branch])
          return
        end

        if on_origin?(branch)
          @repository_lock.hold { @git.capture(["fetch", "-q", REMOTE, "+refs/heads/#{branch}:refs/remotes/#{REMOTE}/#{branch}"]) }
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

      # Rebase the branch onto another branch of the remote, as a rework
      # pass does first (dev#1333): fetched, squashed to one commit when
      # it holds several, replayed — applied, or stopped on conflicts for
      # the pass to hand the agent and `continue!` after.
      #
      # @param onto [String] the PR's base branch
      # @return [Rebase] the rebase, started: applied or in progress
      # @raise [Rebase::FailedError] stopped for any reason but conflicts; the branch as it was
      sig { params(onto: String).returns(Rebase) }
      def rebase(onto:)
        rebase = Rebase.new(git: @git, base: onto, repository_lock: @repository_lock)
        rebase.start!
        rebase
      end

      # Push the branch onto another branch of the remote, fast-forward
      # only: a remote head that moved meanwhile refuses the push.
      #
      # @param remote_branch [String] the remote branch to advance
      # @return [void]
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a refused push
      sig { params(remote_branch: String).void }
      def push_onto(remote_branch)
        @git.capture(["push", REMOTE, "#{branch}:refs/heads/#{remote_branch}"])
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
