# typed: strict
# frozen_string_literal: true

require "dev/value_equality"

module Dev
  module Plan
    # The pull request a node's pass left: the mark that derives `built`
    # (open) or `done` (merged). A closed, unmerged PR is no mark at all —
    # the store never returns one.
    class PullRequest
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [String] the PR's URL
      sig { returns(String) }
      attr_reader :url

      # @return [String] the head branch, `ai/<n>-<slug>` for a node's pass
      sig { returns(String) }
      attr_reader :head

      # @param url [String]
      # @param head [String] the head branch
      # @param merged [Boolean]
      sig { params(url: String, head: String, merged: T::Boolean).void }
      def initialize(url:, head:, merged:)
        @url = url
        @head = head
        @merged = merged
      end

      sig { returns(T::Boolean) }
      def merged?
        @merged
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [url, head, @merged]
      end
    end
  end
end
