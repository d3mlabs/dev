# typed: strict
# frozen_string_literal: true

require_relative "issue_ref"
require_relative "node"
require_relative "plan"

module Dev
  module Plan
    # The port the graph reads plans through: what a plan *is* — bodies,
    # sub-issues, `blocked_by` edges, closures, labels, the PRs the passes
    # left (plans#104, *the domain model is dev's; GitHub is one Store*).
    # A repository named for its aggregate: `fetch` loads one plan whole by
    # its identity. GitHubStore is the first adapter; a store over draft
    # files is the laptop's. The core holds the port and never an adapter.
    class Store
      extend T::Sig
      extend T::Helpers

      abstract!

      # The issue cannot be read by the caller's identity — it does not
      # exist, or lives in a repo the token cannot see. The reader records
      # the ref as unreadable and the check names it; it is not a crash.
      class UnreadableError < RuntimeError; end

      # The store refused the read for the hour's budget, not for the
      # issue: the same read answers once `resets_at` has passed. A
      # driver holds until then (dev#1222); a one-shot read refuses with
      # the instant.
      class RateLimitedError < RuntimeError
        extend T::Sig

        # @return [Time] when the budget is whole again
        sig { returns(Time) }
        attr_reader :resets_at

        # @param message [String] what the store said
        # @param resets_at [Time]
        sig { params(message: String, resets_at: Time).void }
        def initialize(message, resets_at:)
          super(message)
          @resets_at = resets_at
        end
      end

      # The plan by its ref: the issue and its direct sub-issues, each with
      # its marks and edges.
      #
      # @param ref [IssueRef]
      # @return [Plan]
      # @raise [UnreadableError] when the caller cannot read the issue
      # @raise [RateLimitedError] when the store's budget is spent until a known instant
      sig { abstract.params(ref: IssueRef).returns(Plan) }
      def fetch(ref); end

      # The node alone by its ref — its marks and edges, without the page
      # of sub-issues a plan read carries (plans#136): what the walk reads
      # of a blocker nothing has listed yet, a fraction of a plan's price.
      # Its `sub_issue_count` says whether `fetch` has nodes to add.
      #
      # @param ref [IssueRef]
      # @return [Node]
      # @raise [UnreadableError] when the caller cannot read the issue
      # @raise [RateLimitedError] when the store's budget is spent until a known instant
      sig { abstract.params(ref: IssueRef).returns(Node) }
      def fetch_leaf(ref); end

      # Every issue the ref blocks — the other end of each `blocked_by`
      # edge pointing at it, in whatever repo (plans#121): what a change
      # at the ref reaches beyond its own plan, read when an event names
      # it, never with the node. An issue the caller cannot read is left
      # out, as a blocker it cannot read is left out of `blocked_by`.
      #
      # @param ref [IssueRef]
      # @return [Array<IssueRef>]
      # @raise [UnreadableError] when the caller cannot read the issue
      # @raise [RateLimitedError] when the store's budget is spent until a known instant
      sig { abstract.params(ref: IssueRef).returns(T::Array[IssueRef]) }
      def blocking(ref); end

      # Every open plan of a repo — its open issues that are no one's
      # sub-issue: the roots `--org` stands the graph on.
      #
      # @param owner_repo [String] "owner/repo"
      # @return [Array<IssueRef>]
      sig { abstract.params(owner_repo: String).returns(T::Array[IssueRef]) }
      def open_plans(owner_repo); end
    end
  end
end
