# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "driver_identity"

module Dev
  module Plan
    # Who a node's pass is for (plans#139, *three roles on a dispatch*;
    # dev#1298): the logins the PR's `Requested by` line names and whose
    # review it asks — apart from the driver, the identity that starts
    # the pass (`DriverIdentity`), and the writer, the token the pass
    # holds. One or more logins, in the order the store lists them.
    #
    # Derived by one rule, `Reach#requester_of`: the node's human
    # assignees — its assignees less its driver and any machine login —
    # else its plan's the same way, up the ancestors the reach loaded,
    # else the sender of the event that ticked the pass when it has one
    # (plans#121's ticks; the long driver has none), else the driver. So
    # a machine login — the build user, a `[bot]` — is the requester only
    # as the last fallback, the driver's own, and `reviewers` leaves it
    # out: a machine user is never asked for review.
    #
    # Rides the dispatch as the `requester` input, the logins joined by a
    # comma as `bases` are, and reads back off `DEV_PLAN_REQUESTER`.
    class Requester
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A requester with no login: nothing to attribute the pass to.
      class EmptyError < ArgumentError; end

      # What two logins joined into one input are separated by.
      SEPARATOR = ","

      # @return [Array<String>] the logins, in the store's order, each once
      sig { returns(T::Array[String]) }
      attr_reader :logins

      class << self
        extend T::Sig

        # The requester back from the input form (`to_s`): the logins
        # joined by a comma, blanks around them tolerated.
        #
        # @param text [String] the `requester` input as dispatched
        # @return [Requester]
        # @raise [EmptyError] an input naming no login
        sig { params(text: String).returns(Requester) }
        def parse(text)
          new(logins: text.split(SEPARATOR).map(&:strip).reject(&:empty?))
        end

        # The humans among an issue's assignees: every login that is
        # neither the node's driver — the identity handed the work, not
        # asking for it — nor a machine's.
        #
        # @param assignees [Array<String>] the issue's assignees, as the store lists them
        # @param driver [DriverIdentity, nil] the node's driver, when it has one
        # @return [Array<String>]
        sig { params(assignees: T::Array[String], driver: T.nilable(DriverIdentity)).returns(T::Array[String]) }
        def humans(assignees, driver:)
          assignees.reject { |login| login == driver&.login || DriverIdentity.machine?(login) }
        end
      end

      # @param logins [Array<String>] one or more GitHub logins
      # @raise [EmptyError] no login at all
      sig { params(logins: T::Array[String]).void }
      def initialize(logins:)
        raise EmptyError, "a requester names at least one login" if logins.empty?

        @logins = T.let(logins.uniq.freeze, T::Array[String])
      end

      # @return [String] the input form: the logins joined by a comma
      sig { returns(String) }
      def to_s
        logins.join(SEPARATOR)
      end

      # @return [String] `@a, @b` — each login mentioned, as the PR's body names them
      sig { returns(String) }
      def mention
        logins.map { |login| "@#{login}" }.join(", ")
      end

      # @return [String] `` `@a`, `@b` `` — each login in backticks, as a
      #   mark names them: attribution, no mention
      sig { returns(String) }
      def backticked
        logins.map { |login| "`@#{login}`" }.join(", ")
      end

      # The logins a review is asked of: the humans. A machine user — the
      # build user the driver fell back to, a `[bot]` — is never asked,
      # so a requester of machines alone asks nobody.
      #
      # @return [Array<String>]
      sig { returns(T::Array[String]) }
      def reviewers
        logins.reject { |login| DriverIdentity.machine?(login) }
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [logins]
      end
    end
  end
end
