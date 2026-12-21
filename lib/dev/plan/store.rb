# typed: strict
# frozen_string_literal: true

require_relative "issue_ref"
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

      # The plan by its ref: the issue and its direct sub-issues, each with
      # its marks and edges.
      #
      # @param ref [IssueRef]
      # @return [Plan]
      # @raise [UnreadableError] when the caller cannot read the issue
      sig { abstract.params(ref: IssueRef).returns(Plan) }
      def fetch(ref); end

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
