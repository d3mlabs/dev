# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../lifecycle/git"
require_relative "node_worktree"
require_relative "repository_lock"

module Dev
  module Plan
    # The node repo's checkout as a node's pass sees it: read for its git
    # common dir and its `origin` remote, never worked in (dev#1143). A
    # pass runs in a worktree of its own under `<common>/dev/worktrees/<n>`
    # — added here, stood on the bases (the dependencies' PR heads, fan-in
    # merged), the node's branch cut there, or for a rework on the node's
    # existing branch (dev#1333) — and removed here once the pass's mark
    # is on GitHub. The driver's tree and the operator's are
    # never inspected and never moved. Every call goes through
    # Lifecycle::Git: the checkout's, and the one made over each worktree
    # once it is added. Each write to the shared `.git` — a fetch into
    # `refs/remotes/origin/<branch>`, the `worktree add` on it — runs
    # under the checkout's repository lock (dev#1368), so passes of any
    # plans standing up together on one checkout never race a ref.
    class NodeCheckout
      extend T::Sig

      # The checkout has no origin remote to push to.
      class NoOriginError < RuntimeError; end

      # A rework's branch is no longer on origin: nothing to rework.
      class BranchGoneError < RuntimeError; end

      # A branch's head commit as origin has it: the fact a rework's
      # took-it rule reads (dev#1339; plans#128). Every commit dev makes
      # on a node's branch is authored as `DEV_IDENTITY_ENV`, under either
      # executor — the App is the pusher there, never the author — so a
      # head with another author is a hand's.
      class Head < T::Struct
        extend T::Sig

        const :sha, String
        const :author_name, String
        const :author_email, String

        # @return [Boolean] whether dev authored the commit
        sig { returns(T::Boolean) }
        def by_dev?
          author_email == Dev::Lifecycle::Git::DEV_IDENTITY_ENV.fetch("GIT_AUTHOR_EMAIL")
        end

        # @return [String] the author as git prints it: `name <email>`
        sig { returns(String) }
        def author
          "#{author_name} <#{author_email}>"
        end
      end

      REMOTE = NodeWorktree::REMOTE
      # `git log` format for one `Head`: sha, author name, author email,
      # one per line.
      HEAD_FORMAT = "%H%n%an%n%ae"
      # Where a node's worktree lives under the git common dir: inside the
      # repo's own `.git`, so no clone, hosted clean or `dev cd` sees it as
      # a tree of its own.
      WORKTREES_SUBDIRS = T.let(["dev", "worktrees"].freeze, T::Array[String])

      # What makes the git over a worktree's path.
      Gits = T.type_alias { T.proc.params(root: Pathname).returns(Dev::Lifecycle::Git) }
      DEFAULT_GITS = T.let(->(root) { Dev::Lifecycle::Git.new(root:) }, Gits)

      # @param git [Dev::Lifecycle::Git] over the checkout
      # @param repository_lock [RepositoryLock] the checkout's lock, held for each write to its shared `.git`
      # @param gits [Proc] what makes the git over a worktree's path
      sig { params(git: Dev::Lifecycle::Git, repository_lock: RepositoryLock, gits: Gits).void }
      def initialize(git:, repository_lock:, gits: DEFAULT_GITS)
        @git = git
        @repository_lock = repository_lock
        @gits = gits
      end

      # @return [Pathname] the checkout
      sig { returns(Pathname) }
      def root
        @git.root
      end

      # @return [Pathname] the repo's git common dir — the `.git` every
      #   worktree of the repo shares
      sig { returns(Pathname) }
      def common_dir
        Pathname(@git.capture(%w[rev-parse --git-common-dir]).strip).expand_path(root)
      end

      # @param number [Integer] the node's issue number
      # @return [Pathname] `<common>/dev/worktrees/<n>`, whether or not it exists
      sig { params(number: Integer).returns(Pathname) }
      def worktree_path(number)
        WORKTREES_SUBDIRS.reduce(common_dir) { |path, segment| path / segment } / number.to_s
      end

      # Add the node's worktree, stood on the bases with the node's branch
      # cut there: detached on the first base still on the remote, the rest
      # merged in (fan-in — several dependency PRs in one repo — hands the
      # pass the combined state), then `checkout -B <branch>`. A base the
      # remote no longer has was merged and deleted: its work is on the
      # default branch, which stands in when no base remains. A worktree a
      # previous pass left at the path — a failed pass keeps its tree — is
      # removed first, so a re-dispatch starts afresh.
      #
      # @param number [Integer] the node's issue number
      # @param branch [String] the node's branch
      # @param bases [Array<String>] the dependencies' PR heads
      # @param default_branch [String] the repo's default branch
      # @return [NodeWorktree] the worktree, stood and read back
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a fetch, add or merge that failed
      sig { params(number: Integer, branch: String, bases: T::Array[String], default_branch: String).returns(NodeWorktree) }
      def prepare(number:, branch:, bases:, default_branch:)
        present, gone = bases.partition { |base| remote_has?(base) }
        start = present.first || default_branch
        path = stand(number, start)
        worktree = @gits.call(path)
        present.drop(1).each do |base|
          @repository_lock.hold { fetch(base) }
          worktree.capture(["merge", "--no-edit", "#{REMOTE}/#{base}"], env: Dev::Lifecycle::Git::DEV_IDENTITY_ENV)
        end
        worktree.capture(["checkout", "-B", branch])
        sha = worktree.capture(%w[rev-parse HEAD]).strip
        base = NodeWorktree::Base.new(branch: present.last || default_branch, sha: sha, stacked: present, gone: gone, default_branch: default_branch)
        NodeWorktree.new(git: worktree, branch: branch, base: base, repository_lock: @repository_lock)
      end

      # The head of a branch as origin has it now, fetched and read: what
      # a rework pass asks before standing on the branch (dev#1339), since
      # a head a hand authored means the branch was taken from the driver.
      #
      # @param branch [String] the node's branch, the PR's head
      # @return [Head] the head commit and its author
      # @raise [BranchGoneError] origin has no such branch
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a fetch or log that failed
      sig { params(branch: String).returns(Head) }
      def head_of(branch:)
        raise BranchGoneError, "#{REMOTE} no longer has #{branch} — nothing to rework" unless remote_has?(branch)

        @repository_lock.hold { fetch(branch) }
        sha, name, email = @git.capture(["log", "-1", "--format=#{HEAD_FORMAT}", "#{REMOTE}/#{branch}"]).lines(chomp: true)
        Head.new(sha: T.must(sha), author_name: T.must(name), author_email: T.must(email))
      end

      # Add the node's worktree on the node's existing branch, for a rework
      # pass (dev#1333): detached on the branch's head as origin has it,
      # the branch checked out there — the same branch the pass pushes
      # back to under the same PR. A worktree a previous pass left at the
      # path is removed first, as for `prepare`. The remote no longer
      # having the branch — deleted with a closed PR, renamed by hand — is
      # a refusal naming it: there is nothing to rework.
      #
      # @param number [Integer] the node's issue number
      # @param branch [String] the node's branch, the PR's head
      # @param default_branch [String] the repo's default branch
      # @return [NodeWorktree] the worktree on the branch's head, the base
      #   the default branch — a rework's base is the PR's, read off GitHub
      # @raise [BranchGoneError] origin has no such branch
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a fetch or add that failed
      sig { params(number: Integer, branch: String, default_branch: String).returns(NodeWorktree) }
      def prepare_rework(number:, branch:, default_branch:)
        raise BranchGoneError, "#{REMOTE} no longer has #{branch} — nothing to rework" unless remote_has?(branch)

        worktree = @gits.call(stand(number, branch))
        worktree.capture(["checkout", "-B", branch])
        sha = worktree.capture(%w[rev-parse HEAD]).strip
        base = NodeWorktree::Base.new(branch: default_branch, sha: sha, stacked: [], gone: [], default_branch: default_branch)
        NodeWorktree.new(git: worktree, branch: branch, base: base, repository_lock: @repository_lock)
      end

      # Remove a node's worktree and the local branch it held: what a pass
      # does once its PR is open or its node closed. The branch lives on
      # at origin under the PR.
      #
      # @param worktree [NodeWorktree]
      # @return [void]
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a removal git refused
      sig { params(worktree: NodeWorktree).void }
      def remove(worktree)
        @git.capture(["worktree", "remove", "--force", worktree.path.to_s])
        @git.capture(["branch", "-D", worktree.branch])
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

      # Stand the node's worktree detached on a branch as origin has it:
      # the tree a previous pass left at the path removed, the branch
      # fetched, the worktree added — one write to the shared `.git`,
      # under the repository lock.
      #
      # @param number [Integer] the node's issue number
      # @param branch [String] the branch the worktree stands on
      # @return [Pathname] the worktree's path
      # @raise [Dev::Lifecycle::Git::CommandFailedError] a removal, fetch or add that failed
      sig { params(number: Integer, branch: String).returns(Pathname) }
      def stand(number, branch)
        path = worktree_path(number)
        @repository_lock.hold do
          @git.capture(["worktree", "remove", "--force", path.to_s]) if path.exist?
          fetch(branch)
          # `--force`: a path still registered from a tree removed by hand is
          # no reason to refuse; the registration is replaced.
          @git.capture(["worktree", "add", "--force", "--detach", path.to_s, "#{REMOTE}/#{branch}"])
        end
        path
      end

      # @param branch [String]
      # @return [Boolean] whether the remote has the branch
      sig { params(branch: String).returns(T::Boolean) }
      def remote_has?(branch)
        !@git.capture(["ls-remote", "--heads", REMOTE, branch]).strip.empty?
      end

      # Fetch one branch into its remote-tracking ref, whatever the
      # remote's configured refspec. A write to the shared `.git`: every
      # caller holds the repository lock around it.
      #
      # @param branch [String]
      # @return [void]
      sig { params(branch: String).void }
      def fetch(branch)
        @git.capture(["fetch", "-q", REMOTE, "+refs/heads/#{branch}:refs/remotes/#{REMOTE}/#{branch}"])
      end
    end
  end
end
