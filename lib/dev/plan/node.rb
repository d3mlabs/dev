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
    # itself a plan (has sub-issues — a GitHub fact, not a declaration).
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

      sig { returns(IssueRef) }
      attr_reader :ref

      sig { returns(String) }
      attr_reader :title

      sig { returns(Body) }
      attr_reader :body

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
        ).void
      end
      def initialize(ref:, title:, body:, closure: nil, labels: [], assignees: [], blocked_by: [], pull_request: nil,
        parent: nil, sub_issue_count: 0)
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
      end

      # @return [String] "owner/repo"
      sig { returns(String) }
      def repo
        ref.owner_repo
      end

      sig { returns(T::Boolean) }
      def open?
        closure.nil?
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

      # @return [Boolean] whether the issue is a plan of its own (has sub-issues)
      sig { returns(T::Boolean) }
      def sub_plan?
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
