# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "issue_ref"

module Dev
  module Plan
    # The pull request a node's pass left: the mark that derives `built`
    # (open) or `done` (merged). A closed, unmerged PR is no mark at all —
    # the store never returns one.
    #
    # An open PR is a dependent's base only when it can merge (dev#1180):
    # GitHub says whether its head merges cleanly (`mergeable`) and how its
    # checks stand (`checks`), and the two make its `standing` — what the
    # PR row under a built node shows, and whether the derivation lets a
    # dependent stack on it. GitHub computes mergeability lazily, so a
    # fresh PR reads `unknown` for a few seconds: that is a wait, never a
    # guess either way.
    class PullRequest
      extend T::Sig
      include Dev::ValueEquality::Derived

      # Whether the head merges cleanly into the base, as GitHub computed it.
      class Mergeability < T::Enum
        enums do
          Mergeable = new("mergeable")
          Conflicting = new("conflicting")
          # Not yet computed: GitHub answers this on a fresh read.
          Unknown = new("unknown")
        end
      end

      # The check rollup on the PR's head commit.
      class Checks < T::Enum
        enums do
          Pending = new("pending")
          Success = new("success")
          Failure = new("failure")
          # No check runs on the commit: a repo without CI has nothing to be red.
          None = new("none")
        end
      end

      # What the PR is waiting on, from its mergeability and its checks —
      # the PR row's glyph and word (dev#1180). A conflict or a failed check
      # needs a hand on the branch whatever else is pending; a mergeability
      # not yet computed or checks still running is a wait; mergeable and
      # green awaits a hand to merge it.
      class Standing < T::Enum
        extend T::Sig

        enums do
          # Checks running, or mergeability not yet computed: wait.
          Pending = new("pending")
          # Conflicting, or a check failed: a hand is needed on the branch.
          Red = new("red")
          # Mergeable and green: awaiting merge.
          Mergeable = new("mergeable")
        end

        class << self
          extend T::Sig

          # @param mergeable [Mergeability]
          # @param checks [Checks]
          # @return [Standing]
          sig { params(mergeable: Mergeability, checks: Checks).returns(Standing) }
          def of(mergeable, checks)
            return Red if mergeable == Mergeability::Conflicting || checks == Checks::Failure
            return Pending if mergeable == Mergeability::Unknown || checks == Checks::Pending

            Mergeable
          end
        end

        # @return [String] the standing's glyph: ⏳ wait, ❌ a hand on the
        #   branch, ✋ a hand to merge — exhaustive by `T.absurd`
        sig { returns(String) }
        def glyph
          case self
          when Pending then "⏳"
          when Red then "❌"
          when Mergeable then "✋"
          else T.absurd(self)
          end
        end
      end

      # @return [String] the PR's URL
      sig { returns(String) }
      attr_reader :url

      # @return [IssueRef] the PR as `owner/repo#n` — GitHub numbers issues
      #   and pull requests in one sequence per repo, so a PR's coordinate
      #   is an issue ref's shape
      sig { returns(IssueRef) }
      attr_reader :ref

      # @return [String] the head branch, `ai/<n>-<slug>` for a node's pass
      sig { returns(String) }
      attr_reader :head

      # @return [String] the PR's title
      sig { returns(String) }
      attr_reader :title

      sig { returns(Mergeability) }
      attr_reader :mergeable

      sig { returns(Checks) }
      attr_reader :checks

      # @param url [String]
      # @param ref [IssueRef] the PR's `owner/repo#n`
      # @param head [String] the head branch
      # @param title [String]
      # @param merged [Boolean]
      # @param mergeable [Mergeability] whether the head merges cleanly
      # @param checks [Checks] the check rollup on the head commit
      sig do
        params(url: String, ref: IssueRef, head: String, title: String, merged: T::Boolean, mergeable: Mergeability, checks: Checks).void
      end
      def initialize(url:, ref:, head:, title:, merged:, mergeable:, checks:)
        @url = url
        @ref = ref
        @head = head
        @title = title
        @merged = merged
        @mergeable = mergeable
        @checks = checks
      end

      class << self
        extend T::Sig

        # An open PR back from the stream's object (`to_h`): what a board
        # reads. The stream names a PR while it is open — a merged one is
        # the node's `done` — so the PR read back is open.
        #
        # @param hash [Hash] the `pull_request` object of a `state` event
        # @return [PullRequest]
        # @raise [KeyError, IssueRef::MalformedError] on an object of another shape
        sig { params(hash: T::Hash[String, T.untyped]).returns(PullRequest) }
        def from_h(hash)
          new(
            url: hash.fetch("url").to_s,
            ref: IssueRef.parse(hash.fetch("ref").to_s, default_repo: ""),
            head: hash.fetch("head").to_s,
            title: hash.fetch("title").to_s,
            merged: false,
            mergeable: Mergeability.deserialize(hash.fetch("mergeable").to_s),
            checks: Checks.deserialize(hash.fetch("checks").to_s),
          )
        end
      end

      sig { returns(T::Boolean) }
      def merged?
        @merged
      end

      # @return [Boolean] whether the head merges cleanly — not while GitHub has yet to say
      sig { returns(T::Boolean) }
      def mergeable?
        @mergeable == Mergeability::Mergeable
      end

      # @return [Boolean] whether the checks passed, or there are none to pass
      sig { returns(T::Boolean) }
      def checks_green?
        [Checks::Success, Checks::None].include?(@checks)
      end

      # Whether a dependent may stack on this PR: mergeable and green. A
      # conflicting or red branch is no base to build on, and one GitHub
      # has not finished judging is not one yet.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def base?
        mergeable? && checks_green?
      end

      # @return [Standing] what the PR waits on
      sig { returns(Standing) }
      def standing
        Standing.of(@mergeable, @checks)
      end

      # What keeps the PR from being a base, in words — the mergeability
      # first, then the checks; empty for a base.
      #
      # @return [Array<String>] `conflicting`, `mergeability not yet computed`, `checks failed`, `checks running`
      sig { returns(T::Array[String]) }
      def holdups
        holdups = T.let([], T::Array[String])
        holdups << "conflicting" if @mergeable == Mergeability::Conflicting
        holdups << "mergeability not yet computed" if @mergeable == Mergeability::Unknown
        holdups << "checks failed" if @checks == Checks::Failure
        holdups << "checks running" if @checks == Checks::Pending
        holdups
      end

      # The PR as the stream carries it on a built node's `state` event
      # (dev#1180): its coordinate, page, head and title, the two facts
      # GitHub read, and the standing they make with its glyph — so a
      # surface prints what it is handed and keeps no table of its own.
      #
      # @return [Hash] JSON-ready
      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        {
          "ref" => @ref.to_s,
          "url" => @url,
          "head" => @head,
          "title" => @title,
          "mergeable" => @mergeable.serialize,
          "checks" => @checks.serialize,
          "standing" => standing.serialize,
          "glyph" => standing.glyph,
        }
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [url, ref, head, title, @merged, mergeable, checks]
      end
    end
  end
end
