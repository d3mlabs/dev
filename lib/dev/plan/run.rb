# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/value_equality"

module Dev
  module Plan
    # A node's latest run — the execution record the `Plan::Executor` port
    # reads back (plans#104, *the driver holds nothing GitHub does not*):
    # what derives `queued`, `running`, `failed`, `busy` and, for a leaf
    # whose pass succeeded with its mark not yet read, `unmarked`. An executor
    # fact, not a store one: the graph reader takes runs from whoever
    # dispatched them, and a node nothing ever dispatched has none. A run
    # on this machine may also carry the worktree a failed pass kept
    # (dev#1143), for the tally to name.
    class Run
      extend T::Sig
      include Dev::ValueEquality::Derived

      # What a node job's process exits with when it could not take its
      # turn (sysexits' EX_TEMPFAIL): the one spelling an executor reads
      # the `busy` outcome from.
      BUSY_EXIT = 75
      # The URL scheme of a run on this machine: `local:<dispatch id>`,
      # the one the in-process executor answers and its record keeps.
      LOCAL_SCHEME = "local:"

      # Where the run is in its life.
      class Status < T::Enum
        enums do
          Queued = new("queued")
          InProgress = new("in_progress")
          Completed = new("completed")
        end
      end

      # How a completed run ended: a pass's outcome and nothing else
      # (plans#139). A run is always a leaf's pass — a sub-plan has no run,
      # since one driver drives the whole tree and a sub-plan is derived
      # from its nodes — so no outcome ever speaks for a driver, and a
      # node's standing is never read off a run's outcome (dev#1291): the
      # mark on GitHub is the fact, the outcome says how the pass went.
      # `Busy` is the node job's own exit — the workspace was locked by
      # another pass — surfaced by the executor as a conclusion of its own
      # so the driver never retries it as a failure.
      class Outcome < T::Enum
        enums do
          Success = new("success")
          Failure = new("failure")
          Busy = new("busy")
          Neutral = new("neutral")
        end
      end

      # How a completed run's conclusion, as GitHub spells it, reads as an
      # outcome; a conclusion not listed (cancelled, timed out, a startup
      # failure) is a failure.
      OUTCOMES = T.let(
        {
          "success" => Outcome::Success,
          "neutral" => Outcome::Neutral,
          "skipped" => Outcome::Neutral,
        }.freeze,
        T::Hash[String, Outcome],
      )

      class << self
        extend T::Sig

        # @param url [String] a run's url as a stream or a record carries it
        # @return [Boolean] whether it is a page to open — a run on the
        #   forge; an in-process run's `local:` record is not one
        sig { params(url: String).returns(T::Boolean) }
        def page?(url)
          url.start_with?("http://", "https://")
        end

        # A run as GitHub lists it, whichever listing (`gh api`, `gh run
        # list`) it came from: in progress, completed with its outcome,
        # else queued — GitHub's queued, waiting, pending and requested
        # all wait for a slot.
        #
        # @param status [String] GitHub's status word
        # @param conclusion [String] GitHub's conclusion word; empty until the run completes
        # @param url [String] the run's page
        # @return [Run]
        sig { params(status: String, conclusion: String, url: String).returns(Run) }
        def as_listed(status:, conclusion:, url:)
          case status
          when Status::InProgress.serialize
            new(status: Status::InProgress, outcome: nil, url: url)
          when Status::Completed.serialize
            new(status: Status::Completed, outcome: OUTCOMES.fetch(conclusion, Outcome::Failure), url: url)
          else
            new(status: Status::Queued, outcome: nil, url: url)
          end
        end
      end

      sig { returns(Status) }
      attr_reader :status

      # @return [Outcome, nil] nil until the run completes
      sig { returns(T.nilable(Outcome)) }
      attr_reader :outcome

      sig { returns(String) }
      attr_reader :url

      # @return [Pathname, nil] the worktree a failed pass kept on this
      #   machine; nil for a run elsewhere or one that left none
      sig { returns(T.nilable(Pathname)) }
      attr_reader :worktree

      # @return [Pathname, nil] the pass's log under the driver's build record (dev#1155)
      sig { returns(T.nilable(Pathname)) }
      attr_reader :log

      # @return [Integer, nil] the status the pass exited with on this
      #   machine; nil while it runs, when it was signaled, and for a run
      #   elsewhere — GitHub lists a conclusion, not how the pass ended
      sig { returns(T.nilable(Integer)) }
      attr_reader :exit_status

      # @param status [Status]
      # @param outcome [Outcome, nil] the conclusion of a completed run
      # @param url [String] the run's page
      # @param worktree [Pathname, nil] the worktree a failed pass kept
      # @param log [Pathname, nil] the log the pass's output was written to on this machine
      # @param exit_status [Integer, nil] the status the pass exited with on this machine
      sig do
        params(
          status: Status, outcome: T.nilable(Outcome), url: String, worktree: T.nilable(Pathname), log: T.nilable(Pathname),
          exit_status: T.nilable(Integer),
        ).void
      end
      def initialize(status:, outcome:, url:, worktree: nil, log: nil, exit_status: nil)
        @status = status
        @outcome = outcome
        @url = url
        @worktree = worktree
        @log = log
        @exit_status = exit_status
      end

      # @return [Boolean] whether the run is still to end — queued or in progress
      sig { returns(T::Boolean) }
      def in_flight?
        status != Status::Completed
      end

      # @return [Boolean] whether the pass ended on its own — exited, with
      #   a status — rather than being killed or dying with its driver
      #   (dev#1240): a pass that exited reached its own last step, the
      #   mark it leaves on the node; one that did not left nothing there
      sig { returns(T::Boolean) }
      def exited?
        !exit_status.nil?
      end

      # @return [Boolean] whether the url is a page to open — a run on the
      #   forge; an in-process run's `local:` record is not one
      sig { returns(T::Boolean) }
      def page?
        Run.page?(url)
      end

      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [status, outcome, url, worktree, log, exit_status]
      end
    end
  end
end
