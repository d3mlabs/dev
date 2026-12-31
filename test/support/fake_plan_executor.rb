# typed: false
# frozen_string_literal: true

require "dev/plan"

# An in-memory Dev::Plan::Executor — the port the orchestrator runs nodes
# through, so its tests hold for any adapter. `dispatch` records the
# dispatch and answers a run in progress — queued, when the test says the
# executor answers as a dispatching one does — or the run already in
# flight for that node: the port's one rule; `status` answers the runs it
# knows; `runnable?` is false for the repos the test names; `wait` plays
# the next scripted entry — a completion: the node's outcome and, through
# the block the test gave, what GitHub shows afterwards (a PR on the
# node); or a tick: nothing ends, the block alone is what GitHub shows by
# hand — and raises when nothing is scripted, so a loop that would never
# end fails instead. The timeout of every `wait` is kept (`waits`), so a
# test reads the tick the driver waits by, and what the driver handed it
# to ask whether it was woken (`wakers`; dev#1281); `stop` ends every run in
# flight as a failure — a pass a signal ended — and answers their refs,
# as the in-process one does.
class FakePlanExecutor < Dev::Plan::Executor
  class NothingScriptedError < RuntimeError; end

  # @return [Array<Dev::Plan::Dispatch>] every dispatch accepted, in order
  attr_reader :dispatches

  # @return [Array<Array<Dev::Plan::IssueRef>>] the refs of each `status` call, in order
  attr_reader :asked

  # @return [Array<Integer>] the timeout of each `wait`, in order
  attr_reader :waits

  # @return [Array<Proc, nil>] the `woken` of each `wait`, in order: nil from a driver nothing can wake
  attr_reader :wakers

  # @return [Array<Dev::Plan::IssueRef>] what each `stop` ended, flattened
  attr_reader :stopped

  # The url a fresh dispatch's run carries unless the test says otherwise: no page, as an in-process run's.
  RUN_URL = "fake:"

  # @param unrunnable [Array<String>] "owner/repo"s with no checkout here
  # @param dispatched_as [Dev::Plan::Run::Status] the status a fresh dispatch's run answers with
  # @param run_url [String] what a fresh dispatch's run url opens with, the dispatch id after it —
  #   a forge's page prefix when the test wants runs that are the forge's
  def initialize(unrunnable: [], dispatched_as: Dev::Plan::Run::Status::InProgress, run_url: RUN_URL)
    super()
    @unrunnable = unrunnable
    @dispatched_as = dispatched_as
    @run_url = run_url
    @dispatches = []
    @asked = []
    @waits = []
    @wakers = []
    @stopped = []
    @runs = {}
    @script = []
  end

  # A run the executor already knows (another driver's, or one from before
  # this driver restarted).
  #
  # @param ref [Dev::Plan::IssueRef]
  # @param run [Dev::Plan::Run]
  # @return [FakePlanExecutor] self
  def seed(ref, run)
    @runs[ref] = run
    self
  end

  # Script what the next `wait` finishes: the node's run completes with
  # the outcome, then the block runs (the test's "GitHub now shows…").
  #
  # @param ref [Dev::Plan::IssueRef]
  # @param outcome [Dev::Plan::Run::Outcome]
  # @return [FakePlanExecutor] self
  def finish(ref, outcome = Dev::Plan::Run::Outcome::Success, &then_block)
    @script << [ref, outcome, then_block]
    self
  end

  # Script the next `wait` as a tick: no run ends, and the block is what
  # GitHub shows by then (a PR merged by hand, an issue closed by hand).
  #
  # @return [FakePlanExecutor] self
  def tick(&then_block)
    @script << [nil, nil, then_block]
    self
  end

  def dispatch(dispatch)
    ref = dispatch.node || dispatch.plan
    known = @runs[ref]
    return known if known && known.status != Dev::Plan::Run::Status::Completed

    @dispatches << dispatch
    @runs[ref] = Dev::Plan::Run.new(status: @dispatched_as, outcome: nil, url: "#{@run_url}#{dispatch.id}")
  end

  def status(refs)
    @asked << refs
    refs.to_h { |ref| [ref, @runs[ref]] }.compact
  end

  def runnable?(owner_repo)
    !@unrunnable.include?(owner_repo)
  end

  def in_flight?
    @runs.values.any? { |run| run.status != Dev::Plan::Run::Status::Completed }
  end

  def wait(timeout:, woken: nil)
    @waits << timeout
    @wakers << woken
    entry = @script.shift
    raise NothingScriptedError, "a run is in flight and nothing is scripted to finish it" if entry.nil?

    ref, outcome, then_block = entry
    if ref
      run = @runs.fetch(ref) { raise NothingScriptedError, "#{ref} was never dispatched" }
      @runs[ref] = Dev::Plan::Run.new(status: Dev::Plan::Run::Status::Completed, outcome: outcome, url: run.url)
    end
    then_block&.call
  end

  def stop
    ended = @runs.select { |_ref, run| run.in_flight? }
    ended.each do |ref, run|
      @runs[ref] = Dev::Plan::Run.new(status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Failure, url: run.url)
    end
    @stopped.concat(ended.keys)
    ended.keys
  end
end
