# typed: strict
# frozen_string_literal: true

require_relative "body"
require_relative "closure"
require_relative "edge"
require_relative "issue_ref"
require_relative "pull_request"

module Dev
  module Plan
    # One issue as the graph sees it: its identity, the marks GitHub holds
    # about it (closure, labels, assignees, the PR its pass left), the
    # edges it waits on, the plan it is a sub-issue of, and whether it is
    # itself a plan (`plan?`: has sub-issues — a GitHub fact, not a declaration).
    # Read whole by the store; derivation reads it and writes nothing back.
    class Node
      extend T::Sig

      # The one marker the driver reads for a human step (plans#104,
      # *manual is a label*).
      MANUAL_LABEL = "manual"
      # The one marker for "not yet": never dispatched while it is on the
      # node or on its plan's root (plans#104, *readiness and holds are one
      # flag*).
      HELD_LABEL = "held"
      # The mark a failed pass leaves beside its ❌ comment (plans#133, *the
      # failure is a mark on the node*): read everywhere under `held`,
      # lifted by `resume` or by `build` on the node's own ref, and taken
      # off by the next pass at its ⏳ mark.
      FAILED_LABEL = "failed"
      # The hand's rework request (plans#128, *a hand's request is the
      # `rework` label on the node*): put on by `x` at the board or `dev
      # plan rework`, read by every driver of the node's plan into the
      # `rework` state for a built node whose PR is 💥 or ❌, and taken
      # off by the driver that dispatches the pass — or undispatched once
      # the PR is a base or merged. Removed by hand, the ask is withdrawn.
      REWORK_LABEL = "rework"
      # The marks a driver or a hand writes on a node (plans#133), in the
      # order the details screen lists them.
      MARK_LABELS = T.let([HELD_LABEL, FAILED_LABEL, REWORK_LABEL].freeze, T::Array[String])
      # The head branch a node's pass opens its PR from: `ai/<n>-<slug>`.
      BRANCH_PREFIX = "ai/"
      # What the branch's slug is bounded to.
      SLUG_LENGTH = 40

      sig { returns(IssueRef) }
      attr_reader :ref

      sig { returns(String) }
      attr_reader :title

      sig { returns(Body) }
      attr_reader :body

      # @return [String] the login that wrote the body — what the brief's
      #   provenance gate reads; "" for a deleted account
      sig { returns(String) }
      attr_reader :author

      # @return [String, nil] when the issue last changed (GitHub's
      #   `updated_at`, the instant `dev plan` records as `synced_at`);
      #   nil from a store that does not carry it
      sig { returns(T.nilable(String)) }
      attr_reader :updated_at

      # @return [Closure, nil] how the issue was closed; nil while open
      sig { returns(T.nilable(Closure)) }
      attr_reader :closure

      sig { returns(T::Array[String]) }
      attr_reader :labels

      sig { returns(T::Array[String]) }
      attr_reader :assignees

      # @return [Array<IssueRef>] the issues this one waits on
      sig { returns(T::Array[IssueRef]) }
      attr_reader :blocked_by

      # @return [PullRequest, nil] the open or merged PR of its pass
      sig { returns(T.nilable(PullRequest)) }
      attr_reader :pull_request

      # @return [IssueRef, nil] the plan this issue is a sub-issue of
      sig { returns(T.nilable(IssueRef)) }
      attr_reader :parent

      # @return [Integer] how many sub-issues it has
      sig { returns(Integer) }
      attr_reader :sub_issue_count

      # @param ref [IssueRef]
      # @param title [String]
      # @param body [Body]
      # @param closure [Closure, nil]
      # @param labels [Array<String>]
      # @param assignees [Array<String>] logins
      # @param blocked_by [Array<IssueRef>]
      # @param pull_request [PullRequest, nil] the open or merged PR of its pass
      # @param parent [IssueRef, nil]
      # @param sub_issue_count [Integer]
      # @param author [String] the body's author login
      # @param updated_at [String, nil] GitHub's `updated_at`
      sig do
        params(
          ref: IssueRef,
          title: String,
          body: Body,
          closure: T.nilable(Closure),
          labels: T::Array[String],
          assignees: T::Array[String],
          blocked_by: T::Array[IssueRef],
          pull_request: T.nilable(PullRequest),
          parent: T.nilable(IssueRef),
          sub_issue_count: Integer,
          author: String,
          updated_at: T.nilable(String),
        ).void
      end
      def initialize(ref:, title:, body:, closure: nil, labels: [], assignees: [], blocked_by: [], pull_request: nil,
        parent: nil, sub_issue_count: 0, author: "", updated_at: nil)
        @ref = ref
        @title = title
        @body = body
        @closure = closure
        @labels = labels
        @assignees = assignees
        @blocked_by = blocked_by
        @pull_request = pull_request
        @parent = parent
        @sub_issue_count = sub_issue_count
        @author = author
        @updated_at = updated_at
      end

      # The branch a pass of this node works on: `ai/<n>-<slug>`, the slug
      # from the title, bounded; a title with nothing to slug gives
      # `ai/<n>-build`. The store finds the pass's PR by the `ai/<n>-`
      # prefix, so the slug may drift with the title.
      #
      # @return [String]
      sig { returns(String) }
      def branch
        slug = title.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-|-\z/, "")
        slug = slug[0, SLUG_LENGTH].to_s.sub(/-\z/, "")
        "#{branch_prefix}#{slug.empty? ? "build" : slug}"
      end

      # @return [String] `ai/<n>-`, what every pass's branch of this node starts with
      sig { returns(String) }
      def branch_prefix
        "#{BRANCH_PREFIX}#{ref.number}-"
      end

      # @return [String] "owner/repo"
      sig { returns(String) }
      def repo
        ref.owner_repo
      end

      # The same node carrying another body — what the split stages over
      # the one the store read, before the issue is written.
      #
      # @param text [String] the body to carry instead
      # @return [Node]
      sig { params(text: String).returns(Node) }
      def with_body(text)
        self.class.new(
          ref: ref, title: title, body: Body.parse(text, owner_repo: ref.owner_repo), closure: closure, labels: labels,
          assignees: assignees, blocked_by: blocked_by, pull_request: pull_request, parent: parent,
          sub_issue_count: sub_issue_count, author: author, updated_at: updated_at,
        )
      end

      # The same node carrying the labels the store answered after a
      # write (dev#1281) — what a board's act applies to its model, so the
      # row derives from the readback without a second read.
      #
      # @param labels [Array<String>] the labels as the store now answers them
      # @return [Node]
      sig { params(labels: T::Array[String]).returns(Node) }
      def with_labels(labels)
        self.class.new(
          ref: ref, title: title, body: body, closure: closure, labels: labels,
          assignees: assignees, blocked_by: blocked_by, pull_request: pull_request, parent: parent,
          sub_issue_count: sub_issue_count, author: author, updated_at: updated_at,
        )
      end

      # The same node carrying the assignees the store answered after a
      # claim (plans#139, *driving is claiming*) — what the act applies
      # to the reach it drove from, so the driver derives from the
      # readback without a second read.
      #
      # @param assignees [Array<String>] the assignees as the store now answers them
      # @return [Node]
      sig { params(assignees: T::Array[String]).returns(Node) }
      def with_assignees(assignees)
        self.class.new(
          ref: ref, title: title, body: body, closure: closure, labels: labels,
          assignees: assignees, blocked_by: blocked_by, pull_request: pull_request, parent: parent,
          sub_issue_count: sub_issue_count, author: author, updated_at: updated_at,
        )
      end

      sig { returns(T::Boolean) }
      def open?
        closure.nil?
      end

      # The node's PR while it is open (dev#1366): the one rule behind the
      # PR's row on the board and its line in the log, read the same in
      # every state of the node — the row shows a fact of the PR, the
      # state a fact of the pass, so a rework pass under way (`running`),
      # one that failed (`failed`) and one whose mark the store has yet to
      # show (`unmarked`) keep the row a `built` node has. A merged PR is
      # the node's `done`: no row of its own.
      #
      # @return [PullRequest, nil] the PR; nil without one, or once it merged
      sig { returns(T.nilable(PullRequest)) }
      def open_pull_request
        open = pull_request
        open && !open.merged? ? open : nil
      end

      sig { returns(T::Boolean) }
      def manual?
        labels.include?(MANUAL_LABEL)
      end

      # Whether the node itself carries the hold; a hold on its plan's root
      # is the derivation's to read.
      sig { returns(T::Boolean) }
      def held?
        labels.include?(HELD_LABEL)
      end

      # Whether a pass of the node failed and nothing cleared it since.
      sig { returns(T::Boolean) }
      def failed?
        labels.include?(FAILED_LABEL)
      end

      # Whether a hand asked a rework of the node's PR and no driver has
      # dispatched it yet: the `rework` label.
      sig { returns(T::Boolean) }
      def rework_requested?
        labels.include?(REWORK_LABEL)
      end

      # @return [Array<String>] the marks the node carries, of `MARK_LABELS`, in its order
      sig { returns(T::Array[String]) }
      def marks
        MARK_LABELS & labels
      end

      # Whether the issue is a plan of its own — has sub-issues, a GitHub
      # fact — true of a plan's root as of a sub-plan beneath one: what
      # the graph opens beneath it and the board folds (plans#135).
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def plan?
        sub_issue_count.positive?
      end

      sig { returns(T::Boolean) }
      def templated?
        body.templated?
      end

      # @return [Array<Edge>] this node's edges, one per blocker
      sig { returns(T::Array[Edge]) }
      def edges
        blocked_by.map { |blocker| Edge.new(from: ref, to: blocker) }
      end
    end
  end
end
