# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "head_commit"
require_relative "issue_ref"
require_relative "rework_count"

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
    #
    # A PR labelled `workflows-patch` (dev#1181) holds a workflow diff its
    # pass could not push under the App identity — the patch waits in the
    # pass's comment for `dev plan apply-workflows`. Until an operator
    # pushes it the PR is incomplete: no base, whatever GitHub says of its
    # head.
    #
    # A 💥 or ❌ PR carries two more facts the `rework` derivation reads
    # (dev#1338): the last commit on its branch (`head_commit` — whose it
    # is, and whether a pass made it: a hand's commit takes the PR from
    # the driver) and the rework passes the driver spent on it (`rework`,
    # the count comment as read). The store reads both with such a PR
    # alone; on any other they are nil, and so they are on a PR read by
    # a dev before them.
    class PullRequest
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The label a pass sets on its PR when the workflow diff waits in its
      # comment; `apply-workflows` removes it once the patch is pushed.
      WORKFLOWS_PATCH_LABEL = "workflows-patch"
      # What a PR under the label waits on, in words: the row's notice and
      # the dependent's holdup.
      WORKFLOWS_PATCH_NOTICE = "workflow patch awaits an operator push"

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

      # What the PR is waiting on, from its label, its mergeability and its
      # checks — the PR row's glyph and word (dev#1180). A workflow patch
      # awaiting its push comes first: the PR is not whole, and the push
      # moves its head, so whatever GitHub computed is for a head about to
      # change (dev#1181). Then a head that does not merge asks for a
      # rebase, whatever its checks say of a head about to be rewritten
      # (plans#128); then a failed check needs a fix on the branch whatever
      # else is pending; a mergeability not yet computed or checks still
      # running is a wait; mergeable and green awaits a hand to merge it.
      class Standing < T::Enum
        extend T::Sig

        enums do
          # A workflow patch waits in the pass's comment for an operator's push.
          Patch = new("patch")
          # Checks running, or mergeability not yet computed: wait.
          Pending = new("pending")
          # The head does not merge into the base: a rebase is needed.
          Conflicting = new("conflicting")
          # A check failed: a fix is needed on the branch.
          Red = new("red")
          # Mergeable and green: awaiting merge.
          Mergeable = new("mergeable")
        end

        class << self
          extend T::Sig

          # @param mergeable [Mergeability]
          # @param checks [Checks]
          # @param workflows_patch [Boolean] whether a workflow patch awaits its push
          # @return [Standing]
          sig { params(mergeable: Mergeability, checks: Checks, workflows_patch: T::Boolean).returns(Standing) }
          def of(mergeable, checks, workflows_patch:)
            return Patch if workflows_patch
            return Conflicting if mergeable == Mergeability::Conflicting
            return Red if checks == Checks::Failure
            return Pending if mergeable == Mergeability::Unknown || checks == Checks::Pending

            Mergeable
          end
        end

        # Whether a rework pass mends what the PR waits on (dev#1334): a
        # 💥 rebase or a ❌ fix on the branch. A patch, a wait and a hand
        # to merge are nobody's pass.
        #
        # @return [Boolean]
        sig { returns(T::Boolean) }
        def reworkable?
          self == Conflicting || self == Red
        end

        # @return [String] the standing's glyph: 🧩 a patch to push, ⏳ wait,
        #   💥 a rebase, ❌ a fix on the branch, ✋ a hand to merge — exhaustive
        #   by `T.absurd`
        sig { returns(String) }
        def glyph
          case self
          when Patch then "🧩"
          when Pending then "⏳"
          when Conflicting then "💥"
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

      # @return [Array<String>] the PR's label names, as GitHub holds them
      sig { returns(T::Array[String]) }
      attr_reader :labels

      # @return [String, nil] the comment holding the workflow patch, as the
      #   PR body points at it — what a board's Enter on the row opens
      sig { returns(T.nilable(String)) }
      attr_reader :patch_comment

      # @return [HeadCommit, nil] the last commit on the branch — whose,
      #   and whether a pass made it; nil when not read
      sig { returns(T.nilable(HeadCommit)) }
      attr_reader :head_commit

      # @return [ReworkCount, nil] the rework passes spent on the PR, as
      #   its count comment says; nil without one, or when not read
      sig { returns(T.nilable(ReworkCount)) }
      attr_reader :rework

      # @param url [String]
      # @param ref [IssueRef] the PR's `owner/repo#n`
      # @param head [String] the head branch
      # @param title [String]
      # @param merged [Boolean]
      # @param mergeable [Mergeability] whether the head merges cleanly
      # @param checks [Checks] the check rollup on the head commit
      # @param labels [Array<String>] the PR's label names
      # @param patch_comment [String, nil] the comment the body points at for the workflow patch
      # @param head_commit [HeadCommit, nil] the last commit on the branch, read with a 💥/❌ PR
      # @param rework [ReworkCount, nil] the count comment, read with a 💥/❌ PR
      sig do
        params(
          url: String, ref: IssueRef, head: String, title: String, merged: T::Boolean, mergeable: Mergeability, checks: Checks,
          labels: T::Array[String], patch_comment: T.nilable(String), head_commit: T.nilable(HeadCommit), rework: T.nilable(ReworkCount),
        ).void
      end
      def initialize(url:, ref:, head:, title:, merged:, mergeable:, checks:, labels:, patch_comment: nil, head_commit: nil, rework: nil)
        @url = url
        @ref = ref
        @head = head
        @title = title
        @merged = merged
        @mergeable = mergeable
        @checks = checks
        @labels = labels
        @patch_comment = patch_comment
        @head_commit = head_commit
        @rework = rework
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
            # A record a dev before dev#1181 wrote has neither key: no patch.
            labels: hash.fetch("workflows_patch", false) ? [WORKFLOWS_PATCH_LABEL] : [],
            patch_comment: hash["patch_comment"]&.to_s,
            # A record a dev before dev#1338 wrote has neither key: not read.
            head_commit: hash["head_commit"].nil? ? nil : HeadCommit.from_h(hash.fetch("head_commit")),
            rework: hash["rework"].nil? ? nil : ReworkCount.from_h(hash.fetch("rework")),
          )
        end
      end

      # The passes spent on the PR: none without a count comment.
      #
      # @return [Integer]
      sig { returns(Integer) }
      def rework_passes
        @rework&.passes || 0
      end

      # The same PR with the facts the `rework` derivation reads — what
      # the store adds once it has read them for a 💥/❌ PR.
      #
      # @param head_commit [HeadCommit] the last commit on the branch
      # @param rework [ReworkCount, nil] the count comment, if one
      # @return [PullRequest]
      sig { params(head_commit: HeadCommit, rework: T.nilable(ReworkCount)).returns(PullRequest) }
      def with_rework_facts(head_commit:, rework:)
        PullRequest.new(
          url: @url, ref: @ref, head: @head, title: @title, merged: @merged, mergeable: @mergeable, checks: @checks, labels: @labels,
          patch_comment: @patch_comment, head_commit: head_commit, rework: rework,
        )
      end

      sig { returns(T::Boolean) }
      def merged?
        @merged
      end

      # @return [Boolean] whether a workflow patch waits in the pass's comment
      #   for an operator's push — the `workflows-patch` label
      sig { returns(T::Boolean) }
      def workflows_patch?
        @labels.include?(WORKFLOWS_PATCH_LABEL)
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

      # Whether a dependent may stack on this PR: whole, mergeable and
      # green. A PR whose workflow patch awaits its push is not whole; a
      # conflicting or red branch is no base to build on, and one GitHub
      # has not finished judging is not one yet.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def base?
        !workflows_patch? && mergeable? && checks_green?
      end

      # @return [Standing] what the PR waits on
      sig { returns(Standing) }
      def standing
        Standing.of(@mergeable, @checks, workflows_patch: workflows_patch?)
      end

      # Whether a rebase alone mends what the PR waits on (dev#1378): its
      # head does not merge and no check failed — a 💥-only PR, whose
      # rework has nothing for a model turn to fix once the rebase
      # applied; the PR's CI judges the rebased tree. A ❌ PR, conflicting
      # or not, needs the turn.
      #
      # @return [Boolean]
      sig { returns(T::Boolean) }
      def rebase_alone?
        @mergeable == Mergeability::Conflicting && @checks != Checks::Failure
      end

      # The row's text after the ref: the title, the notice when a
      # workflow patch awaits its push, then the page.
      #
      # @return [String] `<title> — <url>`, or `<title> — workflow patch awaits an operator push — <url>`
      sig { returns(String) }
      def caption
        [@title, notice, @url].compact.join(" — ")
      end

      # What keeps the PR from being a base, in words — the patch first,
      # then the mergeability, then the checks; empty for a base.
      #
      # @return [Array<String>] `workflow patch awaits an operator push`, `conflicting`,
      #   `mergeability not yet computed`, `checks failed`, `checks running`
      sig { returns(T::Array[String]) }
      def holdups
        holdups = T.let([], T::Array[String])
        holdups << WORKFLOWS_PATCH_NOTICE if workflows_patch?
        holdups << "conflicting" if @mergeable == Mergeability::Conflicting
        holdups << "mergeability not yet computed" if @mergeable == Mergeability::Unknown
        holdups << "checks failed" if @checks == Checks::Failure
        holdups << "checks running" if @checks == Checks::Pending
        holdups
      end

      # The PR as the stream carries it on a built node's `state` event
      # (dev#1180): its coordinate, page, head and title, the facts GitHub
      # read (mergeability, checks, whether a workflow patch waits), and
      # the standing they make with its glyph — so a surface prints what
      # it is handed and keeps no table of its own — and the rework facts
      # (dev#1338), null on a PR they were not read for.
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
          "workflows_patch" => workflows_patch?,
          "patch_comment" => @patch_comment,
          "standing" => standing.serialize,
          "glyph" => standing.glyph,
          "head_commit" => @head_commit&.to_h,
          "rework" => @rework&.to_h,
        }
      end

      # The page a board opens for the row's detail: the comment holding
      # the workflow patch while one waits and the body points at it, else
      # the PR itself.
      #
      # @return [String]
      sig { returns(String) }
      def detail_page
        (workflows_patch? && @patch_comment) || @url
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [url, ref, head, title, @merged, mergeable, checks, labels, patch_comment, head_commit, rework]
      end

      private

      # @return [String, nil] the notice a row appends while the workflow patch awaits its push
      sig { returns(T.nilable(String)) }
      def notice
        workflows_patch? ? WORKFLOWS_PATCH_NOTICE : nil
      end
    end
  end
end
