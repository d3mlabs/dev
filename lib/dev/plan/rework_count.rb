# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "issues"

module Dev
  module Plan
    # How many rework passes the driver has spent on a PR (dev#1338): one
    # comment on the PR the driver edits in place, read back by its
    # marker — `<!-- dev:rework passes:<n> -->`, `spent` after the count
    # once the cap is — so the count is GitHub's fact, never the
    # driver's memory (plans#104, *the driver holds nothing GitHub does
    # not*). The store reads it with a 💥/❌ PR and hands it on the
    # `PullRequest`; `ReworkLedger` writes it. A PR without the comment
    # has no count: nothing was spent.
    class ReworkCount
      extend T::Sig
      include Dev::ValueEquality::Derived

      MARKER = "dev:rework"
      # What the marker says once the cap is spent: the driver wrote the
      # last failure under it and starts no pass until `resume` resets.
      SPENT = "spent"
      PATTERN = /<!-- #{MARKER} passes:(?<passes>\d+)(?<spent> #{SPENT})? -->/

      # @return [Integer] the passes spent on the PR
      sig { returns(Integer) }
      attr_reader :passes

      # @return [Integer] the comment's id — what an edit addresses
      sig { returns(Integer) }
      attr_reader :comment_id

      # @return [String] the comment's page
      sig { returns(String) }
      attr_reader :comment_url

      # @param passes [Integer]
      # @param spent [Boolean] whether the comment marks the cap spent
      # @param comment_id [Integer]
      # @param comment_url [String]
      sig { params(passes: Integer, spent: T::Boolean, comment_id: Integer, comment_url: String).void }
      def initialize(passes:, spent:, comment_id:, comment_url:)
        @passes = passes
        @spent = spent
        @comment_id = comment_id
        @comment_url = comment_url
      end

      class << self
        extend T::Sig

        # The marker a comment carries for a count.
        #
        # @param passes [Integer]
        # @param spent [Boolean]
        # @return [String] `<!-- dev:rework passes:2 -->`, `<!-- dev:rework passes:3 spent -->`
        sig { params(passes: Integer, spent: T::Boolean).returns(String) }
        def marker(passes:, spent: false)
          "<!-- #{MARKER} passes:#{passes}#{spent ? " #{SPENT}" : ""} -->"
        end

        # The count a comment carries, if it is the count's.
        #
        # @param comment [Issues::Comment]
        # @return [ReworkCount, nil] nil for any other comment
        sig { params(comment: Issues::Comment).returns(T.nilable(ReworkCount)) }
        def parse(comment)
          match = PATTERN.match(comment.body)
          return nil if match.nil?

          new(passes: Integer(T.must(match[:passes])), spent: !match[:spent].nil?, comment_id: comment.id, comment_url: comment.url)
        end

        # The count among a PR's comments: the driver writes one, so the
        # first that carries the marker is it.
        #
        # @param comments [Array<Issues::Comment>] oldest first
        # @return [ReworkCount, nil] nil when none carries the marker
        sig { params(comments: T::Array[Issues::Comment]).returns(T.nilable(ReworkCount)) }
        def find(comments)
          comments.each do |comment|
            count = parse(comment)
            return count if count
          end
          nil
        end

        # The count back from the object `to_h` wrote.
        #
        # @param hash [Hash]
        # @return [ReworkCount]
        # @raise [KeyError, TypeError, ArgumentError] on an object of another shape
        sig { params(hash: T::Hash[String, T.untyped]).returns(ReworkCount) }
        def from_h(hash)
          new(
            passes: Integer(hash.fetch("passes")), spent: hash.fetch("spent") == true,
            comment_id: Integer(hash.fetch("comment_id")), comment_url: hash.fetch("comment_url").to_s,
          )
        end
      end

      # @return [Boolean] whether the comment marks the cap spent
      sig { returns(T::Boolean) }
      def spent?
        @spent
      end

      # @return [Hash] JSON- and YAML-ready
      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        { "passes" => @passes, "spent" => @spent, "comment_id" => @comment_id, "comment_url" => @comment_url }
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@passes, @spent, @comment_id, @comment_url]
      end
    end
  end
end
