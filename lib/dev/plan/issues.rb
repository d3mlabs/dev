# typed: strict
# frozen_string_literal: true

require_relative "issue_ref"
require_relative "sub_issues"

module Dev
  module Plan
    # The port every write to an issue goes through — a body, a label, a
    # comment, a closure, a sub-issue or blocked-by edge — and the reads
    # those writes stand on (plans#137, *`GithubIssues` behind a port, as
    # `GitHubStore` is*). `Store` is what a plan *is*, read whole by its
    # identity; this is what the verbs *do* to one issue at a time.
    # `GithubIssues` is the adapter over the `gh` CLI; a fake stands in
    # for it in tests. The core holds the port and never an adapter.
    class Issues
      extend T::Sig
      extend T::Helpers

      abstract!

      # The forge refused a read or a write, or answered something the
      # adapter cannot read. What a verb rescues when a write may lawfully
      # fail (a label on an issue the token cannot write); an adapter's own
      # error subclasses it.
      class Error < RuntimeError; end

      # The assignees read back after a write do not show it: the login
      # is not among them after an `assign`, or still among them after
      # an `unassign`. The readback is the verdict (plans#139, *driving
      # is claiming*), so a write the forge took without effect is this,
      # never a silent success.
      class AssigneeUnchangedError < Error; end

      # An issue as the forge holds it. `id` is the forge's numeric issue
      # id — what the sub-issue and dependency endpoints key on, distinct
      # from the per-repo `number`; `updated_at` is what `push` records as
      # the sync point.
      Issue = Struct.new(:id, :number, :title, :body, :updated_at, :html_url, keyword_init: true)

      # A comment as the forge holds it: the id an edit addresses, its page
      # URL and its markdown.
      class Comment < T::Struct
        const :id, Integer
        const :url, String
        const :body, String
      end

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @return [Issue]
      # @raise [Error] when the issue can't be fetched
      sig { abstract.params(owner_repo: String, number: Integer).returns(Issue) }
      def get(owner_repo, number); end

      # @param owner_repo [String] "owner/repo"
      # @param title [String]
      # @param body [String]
      # @return [Issue] the created issue
      # @raise [Error] when creation fails
      sig { abstract.params(owner_repo: String, title: String, body: String).returns(Issue) }
      def create(owner_repo, title:, body:); end

      # Replace the issue's body (and optionally its title). The issue
      # answered is the one after the write, whose `updated_at` is the new
      # sync point.
      #
      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @param body [String]
      # @param title [String, nil] new title, or nil to leave unchanged
      # @return [Issue]
      # @raise [Error] when the update fails
      sig do
        abstract.params(
          owner_repo: String,
          number: Integer,
          body: String,
          title: T.nilable(String),
        ).returns(Issue)
      end
      def update(owner_repo, number, body:, title: nil); end

      # The issue's native sub-issues, with what `dev plan pull` renders:
      # state, assignees, and the blocked-by edges of each open one.
      #
      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @return [Array<Dev::Plan::SubIssues::Entry>] the forge's order
      # @raise [Error] when the list can't be fetched
      sig { abstract.params(owner_repo: String, number: Integer).returns(T::Array[SubIssues::Entry]) }
      def sub_issues(owner_repo, number); end

      # @param owner_repo [String] "owner/repo"
      # @param number [Integer]
      # @return [Array<String>] "owner/repo#n" of each issue blocking this one
      # @raise [Error] when the list can't be fetched
      sig { abstract.params(owner_repo: String, number: Integer).returns(T::Array[String]) }
      def blocked_by(owner_repo, number); end

      # Make `sub_issue_id` a native sub-issue of `parent`; a sub-issue may
      # live in another repo than its parent.
      #
      # @param parent [Dev::Plan::IssueRef] the plan to place it under
      # @param sub_issue_id [Integer] the child's numeric id (Issue#id)
      # @return [void]
      # @raise [Error] when the write fails
      sig { abstract.params(parent: IssueRef, sub_issue_id: Integer).void }
      def add_sub_issue(parent, sub_issue_id:); end

      # Put `parent`'s native sub-issue list in this order, so it reads as
      # `graph` does. A list already in order is left alone; the list is
      # read back and the order is the verdict.
      #
      # @param parent [Dev::Plan::IssueRef] the plan
      # @param refs [Array<Dev::Plan::IssueRef>] its sub-issues, in the order wanted
      # @return [void]
      # @raise [Error] when a ref is not a sub-issue, a write fails, or the read-back disagrees
      sig { abstract.params(parent: IssueRef, refs: T::Array[IssueRef]).void }
      def reorder_sub_issues(parent, refs); end

      # Assign a login to an issue, beside whoever is already assigned —
      # a manual node to its plan's champion, a plan to the identity
      # that claims it (plans#139, *driving is claiming*). The answer is
      # the issue's assignees after the write, the readback the caller
      # judges by.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @param login [String]
      # @return [Array<String>] the issue's assignees, read back
      # @raise [AssigneeUnchangedError] the login is not among the assignees read back
      # @raise [Error] when the write fails or the login is not assignable
      sig { abstract.params(ref: IssueRef, login: String).returns(T::Array[String]) }
      def assign(ref, login); end

      # Take one login off an issue's assignees — a driving identity
      # released, so a node inherits its plan's driver again and a root
      # becomes nobody's. The answer is the issue's assignees after the
      # write.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @param login [String]
      # @return [Array<String>] the issue's assignees, read back
      # @raise [AssigneeUnchangedError] the login is still among the assignees read back
      # @raise [Error] when the write fails
      sig { abstract.params(ref: IssueRef, login: String).returns(T::Array[String]) }
      def unassign(ref, login); end

      # Record that `issue` is blocked by `blocker` — the edge the driver
      # walks and `dev plan pull` renders.
      #
      # @param issue [Dev::Plan::IssueRef] the issue that waits
      # @param blocker [Dev::Plan::IssueRef] the issue it waits on
      # @return [void]
      # @raise [Error] when the blocker can't be read or the write fails
      sig { abstract.params(issue: IssueRef, blocker: IssueRef).void }
      def add_blocked_by(issue, blocker); end

      # Leave a comment on an issue — a node's start mark, the agent's
      # reason under a completed closure.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @param body [String] the comment's markdown
      # @return [Comment] the comment as read back
      # @raise [Error] when the write fails
      sig { abstract.params(ref: IssueRef, body: String).returns(Comment) }
      def comment(ref, body); end

      # The issue's comments, oldest first.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @return [Array<Comment>]
      # @raise [Error] when the list can't be fetched
      sig { abstract.params(ref: IssueRef).returns(T::Array[Comment]) }
      def comments(ref); end

      # Replace a comment's body — a node's ⏳ start comment edited into
      # its terminal mark. The body read back is the verdict: a comment
      # deleted meanwhile is a failed write, never a silent no-op.
      #
      # @param ref [Dev::Plan::IssueRef] the issue the comment is on
      # @param id [Integer] the comment's id (Comment#id)
      # @param body [String] the comment's new markdown
      # @return [void]
      # @raise [Error] when the write fails or the body read back is not the one written
      sig { abstract.params(ref: IssueRef, id: Integer, body: String).void }
      def edit_comment(ref, id, body); end

      # Close an issue as completed — the mark a node's pass leaves when
      # the agent stated the node's work already exists (dev#1244).
      #
      # @param ref [Dev::Plan::IssueRef]
      # @return [void]
      # @raise [Error] when the write fails
      sig { abstract.params(ref: IssueRef).void }
      def close_completed(ref); end

      # The issue's labels, by name — what `hold`/`resume` and the build's
      # lift read before they act.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @return [Array<String>]
      # @raise [Error] when the list can't be fetched
      sig { abstract.params(ref: IssueRef).returns(T::Array[String]) }
      def labels(ref); end

      # Put labels on an issue (a `held` at creation, a `hold`). The answer
      # is the issue's labels after the write, the readback the caller
      # judges by.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @param labels [Array<String>]
      # @return [Array<String>] the issue's labels, read back
      # @raise [Error] when the write fails
      sig { abstract.params(ref: IssueRef, labels: T::Array[String]).returns(T::Array[String]) }
      def add_labels(ref, labels); end

      # Take one label off an issue (a `resume`, the build's lift). The
      # answer is the issue's labels after the write.
      #
      # @param ref [Dev::Plan::IssueRef]
      # @param label [String]
      # @return [Array<String>] the issue's labels, read back
      # @raise [Error] when the write fails, the label not being on the issue included
      sig { abstract.params(ref: IssueRef, label: String).returns(T::Array[String]) }
      def remove_label(ref, label); end

      # A login's permission on a repo — what the provenance gate reads
      # before it trusts an issue's author.
      #
      # @param owner_repo [String] "owner/repo"
      # @param login [String]
      # @return [String] `admin`, `write`, `read` or `none`
      # @raise [Error] when the lookup fails (a login that is no collaborator included)
      sig { abstract.params(owner_repo: String, login: String).returns(String) }
      def collaborator_permission(owner_repo, login); end

      # The login the caller is authenticated as — the requester of a
      # `--local` pass, where no driver passed one.
      #
      # @return [String]
      # @raise [Error] when the lookup fails
      sig { abstract.returns(String) }
      def viewer_login; end

      # The repo's default branch — the base of a PR from a node with no
      # dependency PR to stack on.
      #
      # @param owner_repo [String] "owner/repo"
      # @return [String]
      # @raise [Error] when the repo can't be read
      sig { abstract.params(owner_repo: String).returns(String) }
      def default_branch(owner_repo); end
    end
  end
end
