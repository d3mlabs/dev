# typed: false
# frozen_string_literal: true

require "json"
require "pathname"
require "dev/plan"
require "support/pulled_plan_files"

# A driver's stream for a board test (dev#1155): the `dev-plan-build/1`
# objects a driver writes — a node's state, a dispatch, a check finding,
# a pause, the tally — over a demo repo's plan, and the one stream the
# tests share: the driver's over a plan with a leaf, a sub-plan of two
# leaves and an upstream blocker — one driver per tree (plans#139), so
# the sub-plan's leaves are rows of the same stream, their passes runs of
# the same record. `records_of` lands it as real record files under a
# directory, the driver a process the test names or a stand-in it ends
# on teardown.
module BoardStreamFixtures
  REPO = "d3mlabs/demo"
  PLANS = "d3mlabs/plans"
  PARENT_ID = "20261223T100000Z-0001"
  # The dispatch id of demo#22's pass, the sub-plan's running leaf.
  DEMO_22_ID = "20261223T100100Z-0022"

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO, default_org: "d3mlabs")
  end

  # A node's `state` event. `sub_plan` is `nodes`' sign as the driver
  # writes both off one fact (`Node#plan?`): a sub-plan named without a
  # count has one node, so the row reads as a plan either way. `driver`
  # is the login driving the node (dev#1295), nil for nobody.
  def state(ref_text, state, plan:, title: "Node", sub_plan: false, nodes: sub_plan ? 1 : 0, external: false, reason: nil, pr: nil, pull_request: nil,
    run: nil, driver: nil)
    {
      "schema" => "dev-plan-build/1", "event" => "state", "ref" => ref(ref_text).to_s, "plan" => ref(plan).to_s, "title" => title,
      "state" => state, "glyph" => Dev::Plan::State.deserialize(state).glyph, "reason" => reason, "pr" => pr || pull_request&.fetch("url"),
      "pull_request" => pull_request, "run" => run, "external" => external, "sub_plan" => sub_plan, "nodes" => nodes, "driver" => driver,
    }
  end

  # A built node's open PR as the stream's `state` event carries it
  # (dev#1180): `number` is the PR's own, in the repo's one sequence of
  # issues and PRs; the standing and its glyph are spelled by the test,
  # since that is what the board prints.
  def pull_request(number, title:, mergeable: "mergeable", checks: "success", standing: "mergeable", glyph: "✋",
    workflows_patch: false, patch_comment: nil)
    {
      "ref" => "#{REPO}##{number}", "url" => "https://github.com/#{REPO}/pull/#{number}", "head" => "ai/#{number}-x", "title" => title,
      "mergeable" => mergeable, "checks" => checks, "workflows_patch" => workflows_patch, "patch_comment" => patch_comment,
      "standing" => standing, "glyph" => glyph,
    }
  end

  # A built node whose PR carries `workflows-patch` (dev#1181): 🧩, the
  # patch in the node's comment the PR body points at.
  def patched_pull_request(number, title:)
    pull_request(
      number, title: title, standing: "patch", glyph: "🧩", workflows_patch: true,
      patch_comment: "https://github.com/#{REPO}/issues/10#issuecomment-77",
    )
  end

  def dispatch(ref_text, plan:, id:)
    {
      "schema" => "dev-plan-build/1", "event" => "dispatch", "ref" => ref(ref_text).to_s, "plan" => ref(plan).to_s, "id" => id,
      "driver_run" => nil, "run" => "local:#{id}", "bases" => [], "dry" => false,
    }
  end

  def tally(built: [], failed: [])
    {
      "schema" => "dev-plan-build/1", "event" => "tally", "plan" => "#{PLANS}#1", "built" => built.map { |text| ref(text).to_s },
      "failed" => failed.map { |text| ref(text).to_s }, "busy" => [], "held" => [], "not_planned" => [], "manual" => [],
      "worktrees" => {}, "logs" => {},
    }
  end

  # A `check` event as the driver's `check_before_build` writes it (dev#1224's stream).
  def check(level, message, ref_text: nil, plan: "plans#1")
    { "schema" => "dev-plan-build/1", "event" => "check", "plan" => ref(plan).to_s, "level" => level, "ref" => ref_text && ref(ref_text).to_s, "message" => message }
  end

  # A `pause` event as the driver writes it at each pass's head (dev#1225).
  def pause_event(paused, plan: "plans#1")
    { "schema" => "dev-plan-build/1", "event" => "pause", "plan" => ref(plan).to_s, "paused" => paused }
  end

  # The driver's stream: a plan with a leaf, a sub-plan of two leaves —
  # one built, one running, rows of the one stream since the one driver
  # starts them (plans#139) — and an upstream blocker, as the
  # orchestrator speaks it over two passes. A built node carries its PR,
  # numbered after the repo's issues; a sub-plan has no run, reading off
  # its leaves.
  def parent_stream
    [
      state("demo#10", "running", plan: "plans#1", title: "Base", run: "local:20261223T100000Z-0010"),
      state("plans#2", "running", plan: "plans#1", title: "Sub-plan", sub_plan: true, nodes: 2),
      *sub_plan_rows,
      state("demo#30", "built", plan: "plans#3", title: "Prereq elsewhere", external: true, pull_request: pull_request(130, title: "Prereq: the PR")),
      dispatch("demo#10", plan: "plans#1", id: "20261223T100000Z-0010"),
      dispatch("demo#22", plan: "plans#2", id: DEMO_22_ID),
      state("demo#10", "built", plan: "plans#1", title: "Base", pull_request: pull_request(110, title: "Base: the PR")),
    ]
  end

  # The sub-plan's two leaves as the one driver says them: one built, one running.
  def sub_plan_rows
    [
      state("demo#21", "built", plan: "plans#2", title: "First of sub", pull_request: pull_request(121, title: "First: the PR")),
      state("demo#22", "running", plan: "plans#2", title: "Second of sub", run: "local:#{DEMO_22_ID}"),
    ]
  end

  # @return [Dev::Plan::StreamFacts] the stream applied
  def stream_facts(parent: parent_stream)
    Dev::Plan::StreamFacts.new.tap { |facts| parent.each { |event| facts.apply(event) } }
  end

  # The model a board with no pulled files draws: the stream's rows.
  #
  # @return [Array(Dev::Plan::BoardModel, Dev::Plan::StreamFacts)]
  def stream_model(parent: parent_stream)
    facts = stream_facts(parent: parent)
    [Dev::Plan::BoardModel.new(rows: facts.rows), facts]
  end

  # A pass's run as the record that dispatched it holds it (dev#1179).
  #
  # @param ref_text [String] the node or sub-plan
  # @param id [String] the dispatch id
  # @param status [Dev::Plan::Run::Status]
  # @param outcome [Dev::Plan::Run::Outcome, nil]
  # @param dispatched_at [Time]
  # @param log [Pathname, nil] the pass's log
  # @return [Dev::Plan::BuildRecord::RunRecord]
  def run_record(ref_text, id:, status: Dev::Plan::Run::Status::InProgress, outcome: nil, dispatched_at: Time.utc(2026, 12, 23, 10, 0, 0), log: nil)
    ended = status == Dev::Plan::Run::Status::Completed
    Dev::Plan::BuildRecord::RunRecord.new(
      ref: ref(ref_text), dispatch_id: id, status: status, outcome: outcome, exit_status: ended ? 0 : nil, pid: ended ? nil : Process.pid,
      dispatched_at: dispatched_at, ended_at: ended ? dispatched_at + 60 : nil, worktree: nil, log: log,
    )
  end

  # A process standing for a record's driver: alive while the sitting
  # lasts, ended by the interrupt a `q` with nothing in flight sends
  # (dev#1227) and reaped as it ends, so the record reads gone after —
  # never the test process, which that interrupt would end. What a test
  # leaves alive, `teardown` ends.
  def stand_in_driver
    pid = spawn("sleep", "60")
    Process.detach(pid)
    (@stand_ins ||= []) << pid
    pid
  end

  def teardown
    (@stand_ins || []).each { |pid| end_stand_in(pid) }
    super
  end

  def end_stand_in(pid)
    Process.kill("TERM", pid)
  rescue Errno::ESRCH
    nil
  end

  # @return [Integer] the pid of a process already gone
  def gone_pid
    spawn("true").tap { |pid| Process.wait(pid) }
  end

  # The parent driver's run of demo#10: the pass over, succeeded — the
  # one `board_plan`'s PR 110 is the mark of. A plan whose demo#10 has no
  # PR would read the record as a mark not yet shown (`unmarked`,
  # dev#1291), so a test over such a plan names the parent's runs itself.
  #
  # @return [Dev::Plan::BuildRecord::RunRecord]
  def demo_10_run
    run_record("demo#10", id: "20261223T100000Z-0010", status: Dev::Plan::Run::Status::Completed, outcome: Dev::Plan::Run::Outcome::Success)
  end

  # The driver's run of demo#22, the sub-plan's running leaf: under way,
  # its log the record's (`log_path(22)`), as `records_of` writes it.
  #
  # @param record [Dev::Plan::BuildRecord] the record holding the log
  # @return [Dev::Plan::BuildRecord::RunRecord]
  def demo_22_run(record)
    run_record("demo#22", id: DEMO_22_ID, dispatched_at: Time.utc(2026, 12, 23, 10, 1, 0), log: record.log_path(22))
  end

  # Real record files under `dir`: the one driver's record holding
  # `parent` as its stream and `parent_runs` as the runs it dispatched
  # (dev#1179) — demo#10's pass over by default — and, when the stream
  # names demo#22's dispatch, that pass under way with its log written:
  # a sub-plan's leaf is the same driver's run (plans#139). The driver is
  # a local one, as its command says — a rework is asked of a local
  # driver alone (dev#1334) — and a stand-in process unless the test
  # names one; its checkout is `dir`, so its pulled files are
  # `dir/.cursor/plans/`.
  #
  # @param reach [Boolean] whether the build is a `--reach` one
  # @param parent_runs [Array<Dev::Plan::BuildRecord::RunRecord>] the node runs the record holds besides demo#22's
  # @param identity [Dev::Plan::DriverIdentity, nil] the identity the driver drives as (dev#1296); nil for a record from before it was kept
  # @return [Array(Dev::Plan::BuildRecords, Dev::Plan::BuildRecord)] the records, and the driver's
  def records_of(dir, parent: parent_stream, pid: stand_in_driver, reach: true, parent_runs: [demo_10_run],
    identity: Dev::Plan::DriverIdentity.new(login: PulledPlanFiles::DRIVER_LOGIN))
    records = Dev::Plan::BuildRecords.new(root: Pathname(dir) / "builds")
    facts = Dev::Plan::BuildRecord::Driver.new(
      ref: ref("plans#1"), pid: pid, command: "dev plan build #{PLANS}#1 --local", started_at: Time.now, checkout: Pathname(dir), reach: reach, local: true,
      identity: identity,
    )
    record = records.create(id: PARENT_ID, driver: facts)
    parent.each { |event| record.stream_path.open("a") { |stream| stream.write("#{JSON.generate(event)}\n") } }
    parent_runs.each { |run| record.write_run(run) }
    if parent.any? { |event| event["event"] == "dispatch" && event["id"] == DEMO_22_ID }
      record.log_path(22).write("second pass begins\nstill going\n")
      record.write_run(demo_22_run(record))
    end
    [records, record]
  end
end
