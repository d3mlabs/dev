# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "issue_ref"

module Dev
  module Plan
    # One `blocked_by` edge: `from` waits on `to`. GitHub's native issue
    # dependency, read as the graph's only ordering (plans#72); a Consumes
    # entry is the contract that rides it.
    class Edge
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [IssueRef] the issue that waits
      sig { returns(IssueRef) }
      attr_reader :from

      # @return [IssueRef] the issue it waits on
      sig { returns(IssueRef) }
      attr_reader :to

      # @param from [IssueRef] the blocked issue
      # @param to [IssueRef] its blocker
      sig { params(from: IssueRef, to: IssueRef).void }
      def initialize(from:, to:)
        @from = from
        @to = to
      end

      # @return [String] "from → to"
      sig { returns(String) }
      def to_s
        "#{from} → #{to}"
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [from, to]
      end
    end
  end
end
