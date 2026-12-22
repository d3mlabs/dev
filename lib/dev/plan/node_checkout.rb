# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../lifecycle/git"

module Dev
  module Plan
    # The git half of a node's pass, over one checkout: the lock that makes
    # two passes on one checkout take turns, the clean-tree precondition,
    # the move onto the bases (the dependencies' PR heads, fan-in merged),
    # the node's branch, the commit of what the agent left and its push —
    # and the return to where the operator was. Every call goes through
    # Lifecycle::Git; tests run it against real repositories.
    class NodeCheckout
      extend T::Sig

      # Another pass holds this checkout: the `busy` outcome.
      class BusyError < RuntimeError; end

      # What the node job's process exits with on BusyError (sysexits'
      # EX_TEMPFAIL): the one spelling the CLI boundary exits with and the
      # driver reads a `busy` run from, so the two cannot drift apart.
      BUSY_EXIT = 75

      # The tree has changes (tracked or untracked) the pass would sweep
      # into its commit; a pass starts from a clean tree only.
      class DirtyTreeError < RuntimeError; end

      # The checkout has no origin remote to push to.
      class NoOriginError < RuntimeError; end

      LOCK_FILE = "dev-plan-build-node.lock"
      REMOTE = "origin"
      # A gitlink (a nested checkout such as `.ai-flow`) in the sweep's raw
      # diff: `:000000 160000 …` for an added one.
      GITLINK_MODE = "160000"

      # Where the pass moved the checkout, read back once it is there.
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
      end

      # @param git [Dev::Lifecycle::Git] over the checkout
      sig { params(git: Dev::Lifecycle::Git).void }
      def initialize(git:)
        @git = git
      end

      # @return [Pathname] the checkout
      sig { returns(Pathname) }
      def root
        @git.root
      end

      # Hold the checkout's lock for the block. Non-blocking: a pass that
      # finds the lock held is busy, not waiting — the driver's concurrency
      # group queues dispatches; this guards the laptop and a stray second
      # job.
      #
      # @param block [Proc]
      # @return [Object] the block's value
      # @raise [BusyError]
      sig { type_parameters(:R).params(block: T.proc.returns(T.type_parameter(:R))).returns(T.type_parameter(:R)) }
      def with_lock(&block)
        path = lock_path
        File.open(path, File::RDWR | File::CREAT, 0o644) do |file|
          raise BusyError, "another pass holds #{root} (#{path})" unless file.flock(File::LOCK_EX | File::LOCK_NB)

          block.call
        end
      end

      # @return [void]
      # @raise [DirtyTreeError]
      sig { void }
      def ensure_clean!
        status = @git.capture(%w[status --porcelain]).strip
        return if status.empty?

        raise DirtyTreeError, "#{root} has uncommitted changes — a pass starts from a clean tree:\n#{status}"
      end

      # @return [String] the ref the operator was on: the branch name, or
      #   the detached commit
      sig { returns(String) }
      def current_ref
        branch = @git.capture(%w[rev-parse --abbrev-ref HEAD]).strip
        branch == "HEAD" ? @git.capture(%w[rev-parse HEAD]).strip : branch
      end

      # Move the checkout onto the bases and cut the node's branch there:
      # detached on the first base still on the remote, the rest merged in
      # (fan-in — several dependency PRs in one repo — hands the pass the
      # combined state), then `checkout -B <branch>`. A base the remote no
      # longer has was merged and deleted: its work is on the default
      # branch, which stands in when no base remains.
      #
      # @param branch [String] the node's branch
      # @param bases [Array<String>] the dependencies' PR heads
      # @param default_branch [String] the repo's default branch
      # @return [Base] where the checkout stands, read back
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a fetch or merge that failed
      sig { params(branch: String, bases: T::Array[String], default_branch: String).returns(Base) }
      def prepare(branch:, bases:, default_branch:)
        present, gone = bases.partition { |base| remote_has?(base) }
        start = present.first || default_branch
        fetch(start)
        @git.capture(["checkout", "--detach", "#{REMOTE}/#{start}"])
        present.drop(1).each do |base|
          fetch(base)
          @git.capture(["merge", "--no-edit", "#{REMOTE}/#{base}"], env: Dev::Lifecycle::Git::DEV_IDENTITY_ENV)
        end
        @git.capture(["checkout", "-B", branch])
        Base.new(branch: present.last || default_branch, sha: head, stacked: present, gone: gone)
      end

      # Stage everything the agent left — additions, edits, deletions —
      # except a nested checkout's gitlink, which the sweep would otherwise
      # record as a submodule pointer.
      #
      # @return [Boolean] whether anything is staged
      sig { returns(T::Boolean) }
      def stage_changes
        @git.capture(%w[add -A])
        added_gitlinks.each { |path| @git.capture(["reset", "-q", "--", path]) }
        !@git.succeeds?(%w[diff --cached --quiet])
      end

      # @param message [String]
      # @return [String] the commit's sha, read back
      sig { params(message: String).returns(String) }
      def commit(message)
        @git.capture(["commit", "-q", "-m", message], env: Dev::Lifecycle::Git::DEV_IDENTITY_ENV)
        head
      end

      # Push the branch, replacing a previous pass's head but never one
      # that moved since this pass fetched it.
      #
      # @param branch [String]
      # @return [void]
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a refused push
      sig { params(branch: String).void }
      def push(branch)
        fetch(branch) if remote_has?(branch)
        @git.capture(["push", "--force-with-lease", REMOTE, branch])
      end

      # Return to the ref the operator was on — when the tree is clean. A
      # tree the pass left dirty (an agent that died mid-edit) stays on the
      # node's branch for the operator to read, never carried across.
      #
      # @param ref [String] as #current_ref read it
      # @return [Boolean] whether the checkout is back on `ref`
      sig { params(ref: String).returns(T::Boolean) }
      def restore(ref)
        return false unless @git.capture(%w[status --porcelain]).strip.empty?

        @git.capture(["checkout", "-q", ref])
        true
      end

      # @return [String] the `origin` remote's URL
      # @raise [NoOriginError]
      sig { returns(String) }
      def origin_url
        @git.capture(["remote", "get-url", REMOTE]).strip
      rescue Dev::Lifecycle::Git::CommandFailedError => e
        raise NoOriginError, "#{root} has no #{REMOTE} remote: #{e.message}"
      end

      private

      sig { returns(String) }
      def head
        @git.capture(%w[rev-parse HEAD]).strip
      end

      # @param branch [String]
      # @return [Boolean] whether the remote has the branch
      sig { params(branch: String).returns(T::Boolean) }
      def remote_has?(branch)
        !@git.capture(["ls-remote", "--heads", REMOTE, branch]).strip.empty?
      end

      # Fetch one branch into its remote-tracking ref, whatever the
      # remote's configured refspec.
      #
      # @param branch [String]
      # @return [void]
      sig { params(branch: String).void }
      def fetch(branch)
        @git.capture(["fetch", "-q", REMOTE, "+refs/heads/#{branch}:refs/remotes/#{REMOTE}/#{branch}"])
      end

      # @return [Array<String>] paths staged as new gitlinks
      sig { returns(T::Array[String]) }
      def added_gitlinks
        @git.capture(%w[diff --cached --raw --diff-filter=A]).each_line.filter_map do |line|
          meta, path = line.chomp.split("\t", 2)
          next if meta.nil? || path.nil?

          path if meta.split(" ")[1] == GITLINK_MODE
        end
      end

      # @return [Pathname] the lock, in the git common dir so every worktree
      #   of one repo shares it
      sig { returns(Pathname) }
      def lock_path
        common = @git.capture(%w[rev-parse --git-common-dir]).strip
        Pathname(common).expand_path(root) / LOCK_FILE
      end
    end
  end
end
