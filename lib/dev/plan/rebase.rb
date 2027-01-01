# typed: strict
# frozen_string_literal: true

require_relative "../lifecycle/git"
require_relative "repository_lock"

module Dev
  module Plan
    # A rebase of the checked-out branch onto its base, as git has it: one
    # operation that either applied, or stopped on conflicts and is
    # waiting in the working tree to be continued or aborted. A rework
    # pass (dev#1333) starts one on the node's branch, hands a stopped
    # one's unmerged paths to the agent, and continues it after the pass;
    # the policy is the pass's, the git is here. A port of ai-flow's
    # `Rebase` — dev cannot require ai-flow — over Lifecycle::Git.
    #
    # A branch of several commits is squashed to one before the rebase
    # starts, keeping the first commit's message and the folded commits'
    # co-author trailers. One commit stops at most once, so the agent's one
    # pass sees every conflict the branch has with the base; a branch of
    # several commits re-editing the same regions would stop on each in
    # turn.
    #
    # Both the squash and the rebase start from the branch's fork point:
    # the merge-base with the base, lifted over the leading commits whose
    # patch the base already holds (`git cherry`). A branch cut on a
    # dependency's PR head holds that dependency's commits by sha; once
    # the dependency merged — squashed or rebased, under other shas — the
    # merge-base falls below them, and a squash from there would fold the
    # dependency into the branch while the rebase replayed it against the
    # base's copy. The lift forks above them instead.
    #
    # Runs as dev's identity, so the squash is dev's commit and a replayed
    # commit carries dev as committer, and with no editor, so a
    # `--continue` never waits on a message prompt. Every failure that is
    # not a stop aborts first: a rebase this class raises out of leaves
    # the branch as it was, squash undone. The base's fetch writes the
    # checkout's shared `.git`, so it runs under the repository lock
    # (dev#1368); the squash and the replay move the worktree's own
    # branch and need none.
    class Rebase
      extend T::Sig

      # `git rebase` stopped for a reason other than conflicts — a dirty
      # tree, an unknown ref — or the squash before it could not commit.
      # Aborted.
      class FailedError < RuntimeError; end

      # `continue!` found paths still unmerged: the agent left markers.
      # Aborted.
      class UnresolvedError < RuntimeError; end

      # `rebase --continue` failed on the resolved tree — a resolution that
      # left the one commit empty, a hook. Aborted.
      class ContinueFailedError < RuntimeError; end

      # `start!` was called on a rebase already started: one object is one
      # rebase.
      class AlreadyStartedError < RuntimeError; end

      REMOTE = "origin"
      # `rebase --continue` would open an editor for the replayed message.
      NO_EDITOR = T.let({ "GIT_EDITOR" => "true" }.freeze, T::Hash[String, String])
      # The trailer a folded commit's credit travels on through the squash.
      CO_AUTHOR_TRAILER = "Co-authored-by:"
      # `git cherry`'s mark on a commit whose patch the base already holds.
      HELD_BY_BASE = "-"

      # @return [String] the base branch the head is rebased onto
      sig { returns(String) }
      attr_reader :base

      # @return [Array<String>] the paths the rebase stopped on; empty when it applied cleanly
      sig { returns(T::Array[String]) }
      attr_reader :conflicts

      # @return [Integer] the commits the branch held above its fork point,
      #   folded into one before the rebase; 0 when it held one commit and
      #   was rebased as it was
      sig { returns(Integer) }
      attr_reader :squashed

      # @return [String] the base's head as fetched — the commit the branch
      #   sits on once the rebase applied
      sig { returns(String) }
      attr_reader :base_head

      # @return [String] the branch's head as the rebase found it, still
      #   readable by sha after the squash and the rebase
      sig { returns(String) }
      attr_reader :head_before

      # @return [String] the commit everything above is the branch's own,
      #   as resolved: the merge-base, lifted over the leading commits
      #   whose patch the base already holds
      sig { returns(String) }
      attr_reader :fork_point

      # @param git [Dev::Lifecycle::Git] over the checkout, the branch checked out
      # @param base [String] the base branch name
      # @param repository_lock [RepositoryLock] the checkout's lock, held for the base's fetch
      # @param identity [Hash{String => String}] the committer of the squash and the replay
      sig { params(git: Dev::Lifecycle::Git, base: String, repository_lock: RepositoryLock, identity: T::Hash[String, String]).void }
      def initialize(git:, base:, repository_lock:, identity: Dev::Lifecycle::Git::DEV_IDENTITY_ENV)
        @git = git
        @base = base
        @repository_lock = repository_lock
        @identity = identity
        @base_head = T.let("", String)
        @head_before = T.let("", String)
        @fork_point = T.let("", String)
        @conflicts = T.let([], T::Array[String])
        @squashed = T.let(0, Integer)
        @head_before_squash = T.let(nil, T.nilable(String))
        @started = T.let(false, T::Boolean)
        @in_progress = T.let(false, T::Boolean)
      end

      # Fetch the base, squash the branch to one commit when it holds
      # several above its fork point, and replay what is above the fork
      # point onto the base; a stop with unmerged paths is a stopped
      # rebase (`in_progress?`, `conflicts`), any other failure is aborted
      # and raised.
      #
      # @return [void]
      # @raise [FailedError] stopped for any reason but conflicts, or the squash could not commit; aborted
      # @raise [AlreadyStartedError] started twice
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a fetch or a read that failed before anything moved
      sig { void }
      def start!
        raise AlreadyStartedError, "the rebase onto #{@base} was already started" if @started

        @started = true
        @repository_lock.hold { @git.capture(["fetch", "-q", REMOTE, "+refs/heads/#{@base}:refs/remotes/#{REMOTE}/#{@base}"]) }
        @base_head = rev_parse("#{REMOTE}/#{@base}")
        @head_before = rev_parse("HEAD")
        @fork_point = lift_over_base_patches(merge_base)
        squash!
        replay!
      end

      # Whether the rebase is waiting in the working tree: it stopped on
      # conflicts and has been neither continued nor aborted. The object
      # that started it is the one that finishes it, so the state is its own.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def in_progress?
        @in_progress
      end

      # Finish a stopped rebase whose markers were resolved in the working
      # tree and staged.
      #
      # @return [void]
      # @raise [UnresolvedError] paths still unmerged; aborted
      # @raise [ContinueFailedError] git could not continue on the resolved tree; aborted
      sig { void }
      def continue!
        unresolved = unmerged_paths
        unless unresolved.empty?
          abort!
          raise UnresolvedError, "the rebase onto #{@base} was left unresolved (#{unresolved.join(", ")}) — " \
            "aborted; the branch is as it was"
        end

        @git.capture(%w[rebase --continue], env: git_env)
        @in_progress = false
      rescue Dev::Lifecycle::Git::CommandFailedError => e
        abort!
        raise ContinueFailedError, "#{e.message} — aborted; the branch is as it was"
      end

      # Abort the rebase and undo the squash before it: the branch's
      # commits are as they were.
      #
      # @return [void]
      sig { void }
      def abort!
        # A rebase that never got under way (a bad ref) has nothing to
        # abort; git's refusal is no failure of the undo.
        @git.succeeds?(%w[rebase --abort])
        @in_progress = false
        return unless @head_before_squash

        # The aborted rebase left the squashed commit's tree checked out,
        # the same tree the head before the squash has: moving the ref
        # back is all there is to undo.
        @git.capture(["reset", "-q", "--soft", @head_before_squash])
        @head_before_squash = nil
        @squashed = 0
      end

      private

      # Replay what is above the fork point onto the base's head: applied,
      # or stopped with its unmerged paths; any other failure is aborted
      # and raised.
      #
      # @return [void]
      # @raise [FailedError]
      sig { void }
      def replay!
        @git.capture(["rebase", "--onto", "#{REMOTE}/#{@base}", @fork_point], env: git_env)
      rescue Dev::Lifecycle::Git::CommandFailedError => e
        conflicts = unmerged_paths
        if conflicts.empty?
          abort!
          raise FailedError, "#{e.message} — aborted; the branch is as it was"
        end

        @conflicts = conflicts
        @in_progress = true
      end

      # @return [String] the merge-base of the base's head and HEAD
      sig { returns(String) }
      def merge_base
        @git.capture(["merge-base", "#{REMOTE}/#{@base}", "HEAD"]).strip
      end

      # `git cherry` marks each commit above the fork point `-` when the
      # base holds its patch; the fork point moves up to the last of the
      # leading run of them. A `-` above a `+` is the branch's own commit
      # that the base happens to hold (a fix cherry-picked across) and
      # stays the branch's — the rebase drops it on its own.
      #
      # @param fork_point [String]
      # @return [String] the fork point, lifted
      sig { params(fork_point: String).returns(String) }
      def lift_over_base_patches(fork_point)
        lifted = fork_point
        @git.capture(["cherry", "#{REMOTE}/#{@base}", "HEAD", fork_point]).each_line do |line|
          mark, sha = line.split
          break unless mark == HELD_BY_BASE && sha

          lifted = sha
        end
        lifted
      end

      # Fold the branch's commits above its fork point into one commit, as
      # the identity; nothing to do for a branch of one commit.
      #
      # @return [void]
      # @raise [FailedError] the squashed commit could not be made; the head
      #   is back where it was
      sig { void }
      def squash!
        messages = branch_messages
        return if messages.size < 2

        @git.capture(["reset", "-q", "--soft", @fork_point])
        begin
          @git.capture(["commit", "-q", "-m", squashed_message(messages)], env: git_env)
        rescue Dev::Lifecycle::Git::CommandFailedError => e
          @git.capture(["reset", "-q", "--soft", @head_before])
          raise FailedError, "#{e.message} — the branch is as it was"
        end
        @squashed = messages.size
        @head_before_squash = @head_before
      end

      # @return [Array<String>] the messages of the branch's commits above
      #   the fork point, oldest first
      sig { returns(T::Array[String]) }
      def branch_messages
        # -z separates the messages with NULs, the one byte a message cannot hold.
        @git.capture(["log", "-z", "--reverse", "--format=%B", "#{@fork_point}..HEAD"]).split("\0").map(&:strip).reject(&:empty?)
      end

      # The message of one commit standing for several: the first commit's
      # message, carrying the co-author trailers of the folded commits it
      # lacks, so every credit above survives the squash.
      #
      # @param messages [Array<String>] the folded commits' messages, oldest first
      # @return [String]
      sig { params(messages: T::Array[String]).returns(String) }
      def squashed_message(messages)
        first = messages.fetch(0)
        kept = co_author_trailers(first)
        added = messages.drop(1).flat_map { |message| co_author_trailers(message) }.uniq - kept
        return first if added.empty?

        # A trailer block is the message's last paragraph: the added
        # trailers join the first message's block when it has one, start
        # one otherwise.
        "#{first}#{kept.empty? ? "\n\n" : "\n"}#{added.join("\n")}"
      end

      # @param message [String] a commit message
      # @return [Array<String>] its co-author trailer lines, as written
      sig { params(message: String).returns(T::Array[String]) }
      def co_author_trailers(message)
        message.lines.map(&:strip).select { |line| line.start_with?(CO_AUTHOR_TRAILER) }
      end

      # @return [Array<String>] the working tree's unmerged paths
      sig { returns(T::Array[String]) }
      def unmerged_paths
        @git.capture(%w[diff --name-only --diff-filter=U]).split("\n").map(&:strip).reject(&:empty?)
      end

      # @param ref [String]
      # @return [String] the ref's sha
      sig { params(ref: String).returns(String) }
      def rev_parse(ref)
        @git.capture(["rev-parse", ref]).strip
      end

      # @return [Hash{String => String}] the identity, no editor
      sig { returns(T::Hash[String, String]) }
      def git_env
        @identity.merge(NO_EDITOR)
      end
    end
  end
end
