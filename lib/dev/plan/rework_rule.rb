# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "pull_request"

module Dev
  module Plan
    # What governs the `rework` derivation (dev#1338; plans#128's phase
    # 1): the passes the driver may spend on one PR before it stops — the
    # checkout's `plan: rework:`, three unsaid — and the driver's own
    # identity, the login its passes name as their driver (dev#1298; a
    # pass from before that trailer named it as their requester). A built
    # node's 💥 or ❌ PR is the driver's to rework while the last commit
    # on its branch is a pass of that identity's and the count is under
    # the cap; a commit by anyone else — a hand's, the requester's own
    # hand included, or another driver's pass — has taken the PR, and
    # the cap spent leaves it to a hand —
    # `dev plan resume <node>` resets the count, `dev plan rework <node>`
    # asks one more pass regardless. The verdict is a pure function of
    # the PR's facts; the driver that holds the rule derives it, a board
    # over its record derives the same from the rule the record keeps.
    class ReworkRule
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The cap is not a count of passes.
      class InvalidCapError < ArgumentError; end

      # What `plan: rework:` means unsaid.
      DEFAULT_CAP = 3

      # What the rule makes of a PR the driver could rework.
      class Outcome < T::Enum
        enums do
          # The driver's next pass reworks the PR: the node is `rework`.
          Due = new("due")
          # The cap is spent: the node stays `built`, the PR a hand's.
          Spent = new("spent")
          # The last commit on the branch is another's: the node stays
          # `built`, the PR theirs.
          Taken = new("taken")
        end
      end

      # The verdict on one PR: the outcome and the facts it was read from,
      # as the `state` event carries them and a row's reason says them.
      class Verdict
        extend T::Sig
        include Dev::ValueEquality::Derived

        sig { returns(Outcome) }
        attr_reader :outcome

        # @return [Integer] the passes spent so far
        sig { returns(Integer) }
        attr_reader :passes

        sig { returns(Integer) }
        attr_reader :cap

        # @return [String, nil] who took the PR, for `taken`
        sig { returns(T.nilable(String)) }
        attr_reader :author

        sig { returns(PullRequest::Standing) }
        attr_reader :standing

        # @param outcome [Outcome]
        # @param passes [Integer] the passes spent so far
        # @param cap [Integer]
        # @param standing [PullRequest::Standing] the PR's standing the verdict is on
        # @param author [String, nil] who took the PR, for `taken`
        sig { params(outcome: Outcome, passes: Integer, cap: Integer, standing: PullRequest::Standing, author: T.nilable(String)).void }
        def initialize(outcome:, passes:, cap:, standing:, author: nil)
          @outcome = outcome
          @passes = passes
          @cap = cap
          @standing = standing
          @author = author
        end

        # @return [Boolean] whether the driver's next pass reworks the PR
        sig { returns(T::Boolean) }
        def due?
          @outcome == Outcome::Due
        end

        # @return [Boolean] whether the cap is spent
        sig { returns(T::Boolean) }
        def spent?
          @outcome == Outcome::Spent
        end

        # The verdict in words, a row's reason: `rework 1 of 3 — PR ❌
        # red`, `rework cap spent — 3 of 3, PR still 💥 conflicting`,
        # `taken by `login``.
        #
        # @return [String]
        sig { returns(String) }
        def reason
          kind = @outcome
          case kind
          when Outcome::Due then "rework #{@passes + 1} of #{@cap} — PR #{standing_words}"
          when Outcome::Spent then "rework cap spent — #{@passes} of #{@cap}, PR still #{standing_words}"
          when Outcome::Taken then "taken by `#{@author}`"
          else T.absurd(kind)
          end
        end

        # @return [Hash] JSON-ready: the `rework` object of a `state` event
        sig { returns(T::Hash[String, T.untyped]) }
        def to_h
          { "outcome" => @outcome.serialize, "passes" => @passes, "cap" => @cap, "author" => @author }
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [@outcome, @passes, @cap, @standing, @author]
        end

        private

        # @return [String] `❌ red`, `💥 conflicting`
        sig { returns(String) }
        def standing_words
          "#{@standing.glyph} #{@standing.serialize}"
        end
      end

      # @return [Integer] the passes per PR before the driver stops
      sig { returns(Integer) }
      attr_reader :cap

      # @return [String] the login the driver's passes commit as
      sig { returns(String) }
      attr_reader :identity

      # @param cap [Integer] the passes per PR before the driver stops
      # @param identity [String] the driver's login
      # @raise [InvalidCapError] a cap under one
      sig { params(cap: Integer, identity: String).void }
      def initialize(cap:, identity:)
        raise InvalidCapError, "`plan: rework:` is a count of passes, one or more, not #{cap}" unless cap.positive?

        @cap = cap
        @identity = identity
      end

      class << self
        extend T::Sig

        # The rule back from the object `to_h` wrote.
        #
        # @param hash [Hash]
        # @return [ReworkRule]
        # @raise [KeyError, TypeError, ArgumentError, InvalidCapError] on an object of another shape
        sig { params(hash: T::Hash[String, T.untyped]).returns(ReworkRule) }
        def from_h(hash)
          new(cap: Integer(hash.fetch("cap")), identity: hash.fetch("identity").to_s)
        end
      end

      # The rule's verdict on a PR the driver could rework — one that is
      # open and 💥 or ❌. The head commit is the driver's when a pass
      # made it for the identity, compared as GitHub compares logins, case
      # apart; a head commit that could not be read is nobody's claim on
      # the PR, so it stays the driver's.
      #
      # @param pull_request [PullRequest] an open, reworkable PR
      # @return [Verdict]
      sig { params(pull_request: PullRequest).returns(Verdict) }
      def verdict(pull_request)
        passes = pull_request.rework_passes
        head_commit = pull_request.head_commit
        standing = pull_request.standing
        if head_commit && !head_commit.pass_by?(@identity)
          Verdict.new(outcome: Outcome::Taken, passes: passes, cap: @cap, standing: standing, author: head_commit.author)
        elsif passes >= @cap
          Verdict.new(outcome: Outcome::Spent, passes: passes, cap: @cap, standing: standing)
        else
          Verdict.new(outcome: Outcome::Due, passes: passes, cap: @cap, standing: standing)
        end
      end

      # @return [Hash] JSON-ready: what a driver's record keeps of the rule
      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        { "cap" => @cap, "identity" => @identity }
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@cap, @identity]
      end
    end
  end
end
