# typed: strict
# frozen_string_literal: true

require_relative "dispatch"
require_relative "issue_ref"
require_relative "run"

module Dev
  module Plan
    # The port the driver runs nodes through (plans#104, *two ports: the
    # Store reads, the Executor runs*): `dispatch` starts a leaf's pass —
    # never a sub-plan's driver, which plans#139 retired: one driver
    # drives the whole tree — `status` reads back the runs it knows — the
    # facts the derivation turns into `queued`, `running`, `failed` and
    # `busy` — `runnable?` says whether a repo's nodes can run here at all
    # (else they are placeholders in the reach), `in_flight?` / `wait`
    # are what a watching driver blocks on — `wait` for at most the tick
    # the driver re-derives on, since a mark made by hand on GitHub ends
    # no run here (dev#1178) — and `stop` is what a stopped driver ends
    # its runs with (dev#1161). The lock is the port's rule,
    # not each adapter's caller's: a node whose run is in flight — under
    # this driver or another — is never started twice; `dispatch` lists
    # the node's runs under its dispatch name first, a read of the
    # adapter's listing at that moment (plans#139, *a dispatch is found
    # by name*), answers the one in flight and starts nothing.
    #
    # InProcessExecutor is the first adapter: a subprocess per node on
    # this machine. The dispatched one (dev#1106) runs the same contract
    # over `workflow_dispatch`. The orchestrator's tests are written
    # against this port, so an adapter runs them unchanged.
    class Executor
      extend T::Sig
      extend T::Helpers

      abstract!

      # Whether something woke the driver since its pass began (dev#1281):
      # what `wait` asks between its looks, so an act at a board — the
      # record's `wake` touched — ends the wait within a slice.
      Woken = T.type_alias { T.proc.returns(T::Boolean) }
      # The most seconds a wait sleeps before it asks `woken` again.
      WAKE_SLICE = 1

      # Start the dispatch's run: a leaf's pass — unless the node's
      # listing, read now, holds one in flight under its name, which is
      # then the node's run and nothing starts.
      #
      # @param dispatch [Dispatch] what to run, with the id the driver minted
      # @return [Run] the run as accepted: queued or in progress; the run
      #   already in flight when the listing or the lock refused a second one
      sig { abstract.params(dispatch: Dispatch).returns(Run) }
      def dispatch(dispatch); end

      # The latest run of each ref this executor knows a run for. A ref
      # nothing ever dispatched has no entry.
      #
      # @param refs [Array<IssueRef>] the nodes asked about
      # @return [Hash{IssueRef => Run}]
      sig { abstract.params(refs: T::Array[IssueRef]).returns(T::Hash[IssueRef, Run]) }
      def status(refs); end

      # Whether a node of this repo can run through this executor: a
      # checkout on this machine for the in-process one, a stub and
      # access for a dispatched one. A repo that cannot makes its nodes
      # placeholders in the reach, not failures.
      #
      # @param owner_repo [String] "owner/repo"
      # @return [Boolean]
      sig { abstract.params(owner_repo: String).returns(T::Boolean) }
      def runnable?(owner_repo); end

      # Whether a run this executor dispatched or observed is still in
      # flight — something a watching driver has left to wait on.
      #
      # @return [Boolean]
      sig { abstract.returns(T::Boolean) }
      def in_flight?; end

      # Block until a run in flight completes, `timeout` seconds pass, or
      # `woken` answers true, whichever comes first — the wake-up a
      # watching driver reconciles on, any way: a run's end is what it
      # derives a built node from, the tick what it derives a hand-made
      # mark from, a wake what it derives an act at a board from
      # (dev#1281). `woken` is asked at least every WAKE_SLICE seconds
      # while the wait lasts; a driver with nothing to wake it hands
      # none, and the wait sleeps its looks whole. Returns at once when
      # nothing is in flight.
      #
      # @param timeout [Integer] the most seconds to wait, the driver's tick
      # @param woken [Proc, nil] whether the driver was woken; nil when nothing can wake it
      # @return [void]
      sig { abstract.params(timeout: Integer, woken: T.nilable(Woken)).void }
      def wait(timeout:, woken: nil); end

      # End every run this executor started and still has in flight — the
      # driver was stopped — and answer the nodes whose pass was running
      # when it was. Afterwards nothing is in flight; a run another
      # driver holds is left to that driver.
      #
      # @return [Array<IssueRef>] the nodes whose running pass was ended
      sig { abstract.returns(T::Array[IssueRef]) }
      def stop; end
    end
  end
end
