# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/fleet/host_name"
require "dev/fleet/host_runs"
require "dev/fleet/wait_window"
require "dev/lifecycle/workflow_run"
require "dev/lifecycle/workflow_runs"
require "support/fake_fleet_github"
require "support/fake_gh"
require "support/fleet_fixtures"

# The hosts' half of a fleet deploy (dev#1084) over scripted boundaries:
# which hosts have joined (GitHub's runners at the fleet repo), the one
# dispatch per host and the run found by its name, the watch over a
# window, the frame read off a run's log.
transform!(RSpock::AST::Transformation)
class Dev::Fleet::HostRunsTest < Minitest::Test
  include FleetFixtures

  NOON = Time.utc(2026, 12, 31, 12, 0, 0)
  MAC1 = Dev::Fleet::HostName.new("mac1")
  RUN_NAME = "fleet apply mac1 2.4.0 20261231T120000Z-e723"

  def setup
    @github = FakeFleetGithub.new
    @gh = FakeGh.new
    @slept = []
    @now = NOON
  end

  # Time advances only as the watch sleeps.
  def sleep_through(seconds)
    @slept << seconds
    @now += seconds
  end

  def host_runs
    Dev::Fleet::HostRuns.new(
      registry: @github, runs: Dev::Lifecycle::WorkflowRuns.new(gh: @gh, sleeper: ->(seconds) { @slept << seconds }),
      clock: -> { @now }, nonce: -> { "e723" }, sleeper: method(:sleep_through).to_proc,
    )
  end

  def listed(id, status: "queued", conclusion: nil, name: RUN_NAME)
    { "databaseId" => id, "url" => "https://github.com/d3mlabs/fleet/actions/runs/#{id}", "status" => status, "conclusion" => conclusion, "displayTitle" => name }
  end

  def a_run(id, status: "queued", conclusion: nil)
    Dev::Lifecycle::WorkflowRun.new(id: id, url: "https://github.com/d3mlabs/fleet/actions/runs/#{id}", status: status, conclusion: conclusion)
  end

  test "a host has joined when a runner at the fleet repo carries its label and the fleet's, #{what}" do
    Given
    @github.enrolled(FLEET, name: "mac1-fleet", labels: labels, status: status) if labels

    Expect
    host_runs.joined?(fleet: FLEET, host: MAC1) == joined

    Where
    what                                    | labels                   | status    | joined
    "online"                                | ["fleet", "host-mac1"]   | "online"  | true
    "offline (off, not gone)"               | ["fleet", "host-mac1"]   | "offline" | true
    "the host label without the fleet's"    | ["host-mac1"]            | "online"  | false
    "another host's slot"                   | ["fleet", "host-mac2"]   | "online"  | false
    "no runner at all"                      | nil                      | nil       | false
  end

  test "dispatch runs the fleet workflow at the fleet repo with the five inputs, the id minted from the clock and nonce, and finds the run by the name the stub computes" do
    Given
    @gh.answers(["workflow", "run"], with: "").answers(["run", "list"], with: [listed(41, name: "fleet plan mac1 2.4.0 older"), listed(42)])

    When
    dispatched = host_runs.dispatch(fleet: FLEET, host: MAC1, generation: "2.4.0", verb: "apply", asset: "fleet-2.4.0.zip")

    Then
    dispatched == Dev::Fleet::HostRuns::Dispatched.new(host: MAC1, run: a_run(42), dispatched_at: NOON)
    @gh.calls.map(&:argv) == [
      ["workflow", "run", "dev-fleet.yml", "-R", FLEET,
       "-f", "host=mac1", "-f", "generation=2.4.0", "-f", "verb=apply", "-f", "asset=fleet-2.4.0.zip", "-f", "id=20261231T120000Z-e723"],
      ["run", "list", "--workflow", "dev-fleet.yml", "-R", FLEET, "--event", "workflow_dispatch", "--limit", "20",
       "--json", "databaseId,url,status,conclusion,createdAt,updatedAt,displayTitle"],
    ]
  end

  test "a dispatch the forge refuses (no workflow at the fleet repo) bubbles as gh's failure" do
    Given
    @gh.refuses(["workflow", "run"], with: "could not find any workflows named dev-fleet.yml")

    When
    host_runs.dispatch(fleet: FLEET, host: MAC1, generation: "2.4.0", verb: "apply", asset: "fleet-2.4.0.zip")

    Then
    raises Dev::Lifecycle::Gh::CommandFailedError
  end

  test "watch re-reads every unfinished run at the fleet repo each interval until all completed, a finished run read no more" do
    Given "two runs: 42 finishes on the second reading, 43 is already done"
    @gh.answers(["run", "view", "42"], with: listed(42, status: "in_progress"))
      .answers(["run", "view", "42"], with: listed(42, status: "completed", conclusion: "success"))
    dispatched = [
      Dev::Fleet::HostRuns::Dispatched.new(host: MAC1, run: a_run(42), dispatched_at: NOON),
      Dev::Fleet::HostRuns::Dispatched.new(host: Dev::Fleet::HostName.new("mac2"), run: a_run(43, status: "completed", conclusion: "failure"), dispatched_at: NOON),
    ]

    When
    watched = host_runs.watch(fleet: FLEET, dispatched: dispatched, window: Dev::Fleet::WaitWindow.parse("5m"))

    Then
    watched.map { |entry| [entry.host.to_s, entry.run.status, entry.run.conclusion] } == [["mac1", "completed", "success"], ["mac2", "completed", "failure"]]
    watched.map(&:dispatched_at) == [NOON, NOON]
    @gh.calls.map(&:argv) == [["run", "view", "42", "-R", FLEET, "--json", Dev::Lifecycle::WorkflowRuns::FIELDS]] * 2
    @slept == [Dev::Fleet::HostRuns::POLL_INTERVAL_SECONDS]
  end

  test "a watch ends at the window with the run as last read, still pending: a host that is off applies when it is on" do
    Given "the run stays queued; a one-minute window"
    5.times { @gh.answers(["run", "view", "42"], with: listed(42)) }
    dispatched = [Dev::Fleet::HostRuns::Dispatched.new(host: MAC1, run: a_run(42), dispatched_at: NOON)]

    When
    watched = host_runs.watch(fleet: FLEET, dispatched: dispatched, window: Dev::Fleet::WaitWindow.parse("1m"))

    Then "read at 0, 15, 30, 45 and 60 seconds, then the window is up"
    watched == dispatched
    @slept == [15, 15, 15, 15]
    @now == NOON + 60
  end

  test "frame reads the `dev runner` step's lines off the run's log at the fleet repo" do
    Given
    @gh.answers(["run", "view", "42"], with: "fleet\tDownload the plan\t2026-12-31T12:00:01.0000000Z fetched\nfleet\tdev runner\t2026-12-31T12:00:02.0000000Z d3mlabs/fleet@2.4.0 on mac1\n")

    When
    lines = host_runs.frame(fleet: FLEET, run: a_run(42, status: "completed", conclusion: "success"))

    Then
    lines == ["d3mlabs/fleet@2.4.0 on mac1"]
    @gh.calls.map(&:argv) == [["run", "view", "42", "-R", FLEET, "--log"]]
  end

  test "a dispatch is a value: the same host, run and instant; `with` is the same dispatch with the run refreshed" do
    Given
    entry = Dev::Fleet::HostRuns::Dispatched.new(host: MAC1, run: a_run(42), dispatched_at: NOON)

    Expect
    entry == Dev::Fleet::HostRuns::Dispatched.new(host: MAC1, run: a_run(42), dispatched_at: NOON)
    entry != Dev::Fleet::HostRuns::Dispatched.new(host: MAC1, run: a_run(43), dispatched_at: NOON)
    entry.with(a_run(42, status: "completed", conclusion: "success")) ==
      Dev::Fleet::HostRuns::Dispatched.new(host: MAC1, run: a_run(42, status: "completed", conclusion: "success"), dispatched_at: NOON)
  end

  test "the defaults every test here replaces: the clock is the wall clock, the nonce four hex digits, the sleeper Kernel.sleep — a watch really waits outside tests" do
    When "the defaults are asked directly"
    now = Dev::Fleet::HostRuns::DEFAULT_CLOCK.call
    nonce = Dev::Fleet::HostRuns::DEFAULT_NONCE.call
    Dev::Fleet::HostRuns::DEFAULT_SLEEPER.call(15)

    Then
    1 * Kernel.sleep(15)
    now.is_a?(Time)
    now <= Time.now
    nonce.match?(/\A\h{4}\z/)
  end
end
