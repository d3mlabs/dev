# typed: strict
# frozen_string_literal: true

require "dev/value_equality"

module Dev
  module Plan
    # A node's latest run — the execution record the `Plan::Executor` port
    # reads back (plans#104, *the driver holds nothing GitHub does not*):
    # what derives `queued`, `running`, `failed` and `busy`. An executor
    # fact, not a store one: the graph reader takes runs from whoever
    # dispatched them, and a node nothing ever dispatched has none.
    class Run
      extend T::Sig
      include Dev::ValueEquality::Derived

      # Where the run is in its life.
      class Status < T::Enum
        enums do
          Queued = new("queued")
          InProgress = new("in_progress")
          Completed = new("completed")
        end
      end

      # How a completed run ended. `Busy` is the node job's own exit — the
      # workspace was locked by another pass — surfaced by the executor as
      # a conclusion of its own so the driver never retries it as a failure.
      class Outcome < T::Enum
        enums do
          Success = new("success")
          Failure = new("failure")
          Busy = new("busy")
          Neutral = new("neutral")
        end
      end

      sig { returns(Status) }
      attr_reader :status

      # @return [Outcome, nil] nil until the run completes
      sig { returns(T.nilable(Outcome)) }
      attr_reader :outcome

      sig { returns(String) }
      attr_reader :url

      # @param status [Status]
      # @param outcome [Outcome, nil] the conclusion of a completed run
      # @param url [String] the run's page
      sig { params(status: Status, outcome: T.nilable(Outcome), url: String).void }
      def initialize(status:, outcome:, url:)
        @status = status
        @outcome = outcome
        @url = url
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [status, outcome, url]
      end
    end
  end
end
