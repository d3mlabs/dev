# typed: false
# frozen_string_literal: true

require "json"
require "pathname"
require "test_helper"
require "dev/plan"
require "support/plan_pull_requests"

transform!(RSpock::AST::Transformation)
class Dev::Plan::BuildEventTest < Minitest::Test
  State = Dev::Plan::State
  Run = Dev::Plan::Run
  DEV = "d3mlabs/dev"

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: DEV)
  end

  WAIT_ON_SIX = Dev::Plan::Derivation::Wait.new(ref: Dev::Plan::IssueRef.new(owner_repo: DEV, number: 6), why: "ready")

  def node(text, title: "Node", parent: "plans#1", pull_request: nil, sub_issue_count: 0, labels: [])
    Dev::Plan::Node.new(
      ref: ref(text), title: title, body: Dev::Plan::Body.parse("# #{title}\n", owner_repo: DEV), closure: nil, labels: labels,
      assignees: [], blocked_by: [], pull_request: pull_request, parent: parent && ref(parent), sub_issue_count: sub_issue_count,
      author: "maintainer", updated_at: "2026-12-19T09:00:00Z",
    )
  end

  def dispatch(node: "dev#7", bases: [])
    Dev::Plan::Dispatch.new(
      plan: ref("plans#1"), node: ref(node), bases: bases, requester: Dev::Plan::Requester.new(logins: ["operator"]),
      driver: Dev::Plan::DriverIdentity.new(login: "operator"),
      id: "20261221T120000Z-abcd",
      driver_run: "https://github.com/d3mlabs/plans/actions/runs/3", runner: "local",
    )
  end

  test "a check finding: #{level.serialize} reads as #{glyph}, the ref shortened, the JSON whole" do
    Given
    check = Dev::Plan::Check.new(level: level, message: "has no Provides", ref: ref_text && ref(ref_text))
    event = Dev::Plan::BuildEvent::CheckFinding.new(check: check, plan: "d3mlabs/plans#1")

    Expect
    event.line(from: DEV) == "#{glyph} #{level.serialize}: #{shown}has no Provides"
    JSON.parse(event.json) == {
      "schema" => "dev-plan-build/1", "event" => "check", "plan" => "d3mlabs/plans#1", "level" => level.serialize,
      "ref" => ref_text && ref(ref_text).to_s, "message" => "has no Provides"
    }

    Where
    level                               | ref_text | glyph   | shown
    Dev::Plan::Check::Level::Failure    | "dev#7"  | "{{x}}" | "dev#7 "
    Dev::Plan::Check::Level::Notice     | nil      | "{{i}}" | ""
  end

  test "a dispatch event carries the id, the driver's run and the run started; dry, it only would" do
    Given
    run = Run.new(status: Run::Status::InProgress, outcome: nil, url: "local:20261221T120000Z-abcd")
    started = Dev::Plan::BuildEvent::Dispatched.new(dispatch: dispatch(bases: ["ai/5-base"]), run: run, dry: false)
    would = Dev::Plan::BuildEvent::Dispatched.new(dispatch: dispatch(node: "dev#8"), run: nil, dry: true)

    Expect
    started.line(from: DEV) == "{{v}} dispatched dev#7 of plans#1 on ai/5-base — 20261221T120000Z-abcd"
    JSON.parse(started.json) == {
      "schema" => "dev-plan-build/1", "event" => "dispatch", "ref" => "d3mlabs/dev#7", "plan" => "d3mlabs/plans#1",
      "id" => "20261221T120000Z-abcd", "driver_run" => "https://github.com/d3mlabs/plans/actions/runs/3",
      "run" => "local:20261221T120000Z-abcd", "bases" => ["ai/5-base"], "dry" => false
    }
    would.line(from: DEV) == "would dispatch dev#8 of plans#1"
    JSON.parse(would.json).values_at("ref", "run", "dry") == ["d3mlabs/dev#8", nil, true]
    !JSON.parse(would.json).key?("sub_plan")
  end

  test "a dispatch whose run is a page on the forge prints its link after the id (dev#1106)" do
    Given
    run = Run.new(status: Run::Status::Queued, outcome: nil, url: "https://github.com/d3mlabs/dev/actions/runs/42")
    started = Dev::Plan::BuildEvent::Dispatched.new(dispatch: dispatch, run: run, dry: false)

    Expect
    started.line(from: DEV) == "{{v}} dispatched dev#7 of plans#1 — 20261221T120000Z-abcd — https://github.com/d3mlabs/dev/actions/runs/42"
  end

  test "a state event is the node's row — its plan, the state with its glyph, the reason, the PR or run — #{label}" do
    Given
    pull_request = pr_head && PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/9", head: pr_head)
    derived = Dev::Plan::Derivation::Derived.new(state: state, hold: hold, waits_on: waits_on)
    run = run_url && Run.new(status: Run::Status::InProgress, outcome: nil, url: run_url)
    event = Dev::Plan::BuildEvent::NodeState.new(node: node("dev#7", pull_request: pull_request), derived: derived, run: run, external: external)

    Expect
    event.line(from: DEV) == line
    JSON.parse(event.json).values_at("event", "ref", "plan", "state", "glyph", "reason", "pr", "run", "external", "sub_plan", "nodes") ==
      ["state", "d3mlabs/dev#7", "d3mlabs/plans#1", state.serialize, state.glyph, reason, pull_request&.url, run_url, external, false, 0]

    Where
    label                 | state          | hold              | waits_on                                                     | pr_head | run_url      | external | reason                       | line
    "ready, in its plan"  | State::Ready   | nil               | []                                                           | nil     | nil          | false    | nil                          | "🟢 ready       dev#7  Node"
    "external, held"      | State::Held    | "held by its plan" | []                                                          | nil     | nil          | true     | "held by its plan"           | "⏸️ held        dev#7  Node (plans#1)\n                      ↳ held by its plan"
    "blocked"             | State::Blocked | nil               | [WAIT_ON_SIX]                                                | nil     | nil          | false    | "blocked by d3mlabs/dev#6 (ready)" | "⛔ blocked     dev#7  Node\n                      ↳ blocked by dev#6 (ready)"
    "built, with its PR"  | State::Built   | nil               | []                                                           | "ai/7"  | nil          | false    | nil                          | "🛠️ built       dev#7  Node\n  ✋ mergeable   dev#9  ai/7 — https://github.com/d3mlabs/dev/pull/9"
    "running, with a run" | State::Running | nil               | []                                                           | nil     | "local:abcd" | false    | nil                          | "⏳ running     dev#7  Node — local:abcd"
  end

  # dev#1295: every state event says whose the node is; a `driven-by` one
  # is the driver's refusal to start another's node, the login its reason.
  test "a state event carries the node's driver as `driver` — #{label}" do
    Given
    derived = Dev::Plan::Derivation::Derived.new(state: state, driver: driver)
    event = Dev::Plan::BuildEvent::NodeState.new(node: node("dev#7"), derived: derived, run: nil, external: false, driver: driver)

    Expect
    event.line(from: DEV) == line
    JSON.parse(event.json).values_at("state", "driver", "reason") == [state.serialize, login, reason]

    Where
    label                     | state           | driver                                        | login   | reason                                         | line
    "ready, the driver's own" | State::Ready    | Dev::Plan::DriverIdentity.new(login: "bob")   | "bob"   | nil                                            | "🟢 ready       dev#7  Node"
    "driven by another login" | State::DrivenBy | Dev::Plan::DriverIdentity.new(login: "alice") | "alice" | "driven by `alice`"                            | "🪪 driven-by   dev#7  Node\n                      ↳ driven by `alice`"
    "driven by nobody"        | State::DrivenBy | nil                                           | nil     | "no driver — not driven until one is assigned" | "🪪 driven-by   dev#7  Node\n                      ↳ no driver — not driven until one is assigned"
  end

  # dev#1180: a built node's PR is a row of its own under the node's line,
  # set in by one level and opening with the PR's standing — ⏳ while
  # checks run or GitHub has yet to say whether it merges, 💥 conflicting
  # (plans#128: ahead of the checks), ❌ a check failed, ✋ mergeable and
  # green — then the PR's ref, title and page; the `state` event carries
  # the PR as an object with the two facts, the standing and its glyph. A
  # merged PR is the node's `done`: no row, no object.
  test "a built node's state event carries its PR — #{label} — as an object and a row under the node's line" do
    Given
    pull_request = PlanPullRequests.pull_request(
      url: "https://github.com/d3mlabs/dev/pull/30", head: "ai/7-node", title: "Node: the PR", mergeable: mergeable, checks: checks,
    )
    event = Dev::Plan::BuildEvent::NodeState.new(
      node: node("dev#7", pull_request: pull_request), derived: Dev::Plan::Derivation::Derived.new(state: State::Built), run: nil, external: false,
    )

    Expect
    event.line(from: DEV) == "🛠️ built       dev#7  Node\n#{pr_line}"
    JSON.parse(event.json).fetch("pull_request") == {
      "ref" => "d3mlabs/dev#30", "url" => "https://github.com/d3mlabs/dev/pull/30", "head" => "ai/7-node", "title" => "Node: the PR",
      "mergeable" => mergeable.serialize, "checks" => checks.serialize, "workflows_patch" => false, "patch_comment" => nil,
      "standing" => standing, "glyph" => glyph, "head_commit" => nil, "rework" => nil,
    }
    JSON.parse(event.json).fetch("pr") == "https://github.com/d3mlabs/dev/pull/30"

    Where
    label                     | mergeable                                         | checks                                  | standing      | glyph | pr_line
    "mergeable and green"     | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Success | "mergeable"   | "✋"   | "  ✋ mergeable   dev#30  Node: the PR — https://github.com/d3mlabs/dev/pull/30"
    "checks running"          | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Pending | "pending"     | "⏳"   | "  ⏳ pending     dev#30  Node: the PR — https://github.com/d3mlabs/dev/pull/30"
    "mergeability unknown"    | Dev::Plan::PullRequest::Mergeability::Unknown     | Dev::Plan::PullRequest::Checks::Success | "pending"     | "⏳"   | "  ⏳ pending     dev#30  Node: the PR — https://github.com/d3mlabs/dev/pull/30"
    "conflicting"             | Dev::Plan::PullRequest::Mergeability::Conflicting | Dev::Plan::PullRequest::Checks::Success | "conflicting" | "💥"   | "  💥 conflicting dev#30  Node: the PR — https://github.com/d3mlabs/dev/pull/30"
    "conflicting and red"     | Dev::Plan::PullRequest::Mergeability::Conflicting | Dev::Plan::PullRequest::Checks::Failure | "conflicting" | "💥"   | "  💥 conflicting dev#30  Node: the PR — https://github.com/d3mlabs/dev/pull/30"
    "a check failed"          | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Failure | "red"         | "❌"   | "  ❌ red         dev#30  Node: the PR — https://github.com/d3mlabs/dev/pull/30"
  end

  # dev#1366: the row follows the PR, not the state. A rework pass under
  # way reads `running` off its run record, a failed one `failed`, one
  # whose pass ended before the store shows the PR `unmarked` — and the
  # PR is open through all three, so its row stays.
  test "a #{state.serialize} node with an open PR carries it as an object and a row under its line, as a built one does (dev#1366)" do
    Given
    pull_request = PlanPullRequests.pull_request(
      url: "https://github.com/d3mlabs/dev/pull/30", head: "ai/7-node", title: "Node: the PR", mergeable: mergeable, checks: checks,
    )
    run = run_url && Run.new(status: Run::Status::InProgress, outcome: nil, url: run_url)
    event = Dev::Plan::BuildEvent::NodeState.new(
      node: node("dev#7", pull_request: pull_request), derived: Dev::Plan::Derivation::Derived.new(state: state), run: run, external: false,
    )

    Expect
    event.line(from: DEV) == "#{node_line}\n#{pr_line}"
    JSON.parse(event.json).fetch("pull_request").values_at("ref", "standing", "glyph") == ["d3mlabs/dev#30", standing, glyph]

    Where
    state           | mergeable                                         | checks                                  | run_url      | standing      | glyph | node_line                                | pr_line
    State::Running  | Dev::Plan::PullRequest::Mergeability::Conflicting | Dev::Plan::PullRequest::Checks::Success | "local:abcd" | "conflicting" | "💥"   | "⏳ running     dev#7  Node — local:abcd" | "  💥 conflicting dev#30  Node: the PR — https://github.com/d3mlabs/dev/pull/30"
    State::Failed   | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Failure | nil          | "red"         | "❌"   | "❌ failed      dev#7  Node"              | "  ❌ red         dev#30  Node: the PR — https://github.com/d3mlabs/dev/pull/30"
    State::Unmarked | Dev::Plan::PullRequest::Mergeability::Mergeable   | Dev::Plan::PullRequest::Checks::Pending | nil          | "pending"     | "⏳"   | "⌛ unmarked    dev#7  Node\n                      ↳ #{Dev::Plan::Derivation::Derived::UNSEEN_MARK}" | "  ⏳ pending     dev#30  Node: the PR — https://github.com/d3mlabs/dev/pull/30"
  end

  test "a done node's merged PR is no row and no object: the node's line carries the PR's page as before" do
    Given
    merged = PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/30", head: "ai/7-node", merged: true)
    event = Dev::Plan::BuildEvent::NodeState.new(
      node: node("dev#7", pull_request: merged), derived: Dev::Plan::Derivation::Derived.new(state: State::Done), run: nil, external: false,
    )

    Expect
    event.line(from: DEV) == "✅ done        dev#7  Node — https://github.com/d3mlabs/dev/pull/30"
    JSON.parse(event.json).values_at("pr", "pull_request") == ["https://github.com/d3mlabs/dev/pull/30", nil]
  end

  test "a state line opens with the graph renderer's column, so a node reads the same in `graph` and in `build`" do
    Given
    column = Dev::Plan::StateColumn.new
    lines = [State::Held, State::Ready, State::Placeholder].map do |state|
      Dev::Plan::BuildEvent::NodeState.new(node: node("dev#7"), derived: Dev::Plan::Derivation::Derived.new(state: state), run: nil, external: false)
        .line(from: DEV)
    end

    Expect
    lines.all? { |line| Dev::Plan::DisplayWidth.cells(line[0...line.index("dev#7")]) == column.width + 1 }
    lines.map { |line| line.split("dev#7").first } == [State::Held, State::Ready, State::Placeholder].map { |state| "#{column.cell(state)} " }
  end

  test "a tally names each node under the state it ended in — a failed node with the worktree its pass kept — nothing when none did" do
    Given
    states = {
      ref("dev#1") => State::Built, ref("dev#2") => State::Failed, ref("dev#3") => State::Busy, ref("dev#4") => State::Held,
      ref("dev#5") => State::NoChanges, ref("dev#6") => State::Manual, ref("dev#7") => State::Done, ref("dev#8") => State::Blocked,
      ref("dev#9") => State::DrivenBy,
    }
    worktrees = { ref("dev#2") => Pathname("/src/dev/.git/dev/worktrees/2") }
    logs = { ref("dev#1") => Pathname("/state/dev/plan-builds/20261223T100000Z-ab12/1.log"), ref("dev#2") => Pathname("/state/dev/plan-builds/20261223T100000Z-ab12/2.log") }
    full = Dev::Plan::BuildEvent::Tally.new(plan: "d3mlabs/plans#1", states: states, worktrees: worktrees, logs: logs)
    empty = Dev::Plan::BuildEvent::Tally.new(plan: "d3mlabs/plans#1", states: { ref("dev#7") => State::Done })

    Expect "the failed node's line names its log beside the worktree; a built node's log is in the JSON alone; the driven-by node counts beside the held (dev#1295)"
    full.line(from: DEV) == "tally — built: dev#1 · failed: dev#2 (worktree: /src/dev/.git/dev/worktrees/2, " \
      "log: /state/dev/plan-builds/20261223T100000Z-ab12/2.log) · busy: dev#3 · held: dev#4 · driven by: dev#9 · not planned: dev#5 · manual: dev#6"
    JSON.parse(full.json) == {
      "schema" => "dev-plan-build/1", "event" => "tally", "plan" => "d3mlabs/plans#1", "built" => ["d3mlabs/dev#1"],
      "failed" => ["d3mlabs/dev#2"], "busy" => ["d3mlabs/dev#3"], "held" => ["d3mlabs/dev#4"], "driven_by" => ["d3mlabs/dev#9"],
      "not_planned" => ["d3mlabs/dev#5"], "manual" => ["d3mlabs/dev#6"], "stopped" => [], "continuing" => [],
      "worktrees" => { "d3mlabs/dev#2" => "/src/dev/.git/dev/worktrees/2" },
      "logs" => {
        "d3mlabs/dev#1" => "/state/dev/plan-builds/20261223T100000Z-ab12/1.log",
        "d3mlabs/dev#2" => "/state/dev/plan-builds/20261223T100000Z-ab12/2.log",
      }
    }
    full.refs(State::Failed) == [ref("dev#2")]
    empty.line(from: DEV) == "tally: nothing built, failed, busy, held, driven by, not planned or manual"
    JSON.parse(empty.json).values_at("stopped", "continuing", "worktrees", "logs") == [[], [], {}, {}]
  end

  test "a stopped driver's tally names the nodes whose pass it ended under `stopped`, the kept worktree and log beside each, after the states; the line read back from the stream is the line (dev#1161)" do
    Given "a node built before the stop, one whose pass the stop ended, and a tally written without the key by an earlier dev"
    worktrees = { ref("dev#2") => Pathname("/src/dev/.git/dev/worktrees/2") }
    logs = { ref("dev#2") => Pathname("/state/dev/plan-builds/20261223T100000Z-ab12/2.log") }
    tally = Dev::Plan::BuildEvent::Tally.new(
      plan: "d3mlabs/plans#1", states: { ref("dev#1") => State::Built, ref("dev#2") => State::Running }, stopped: [ref("dev#2")],
      worktrees: worktrees, logs: logs,
    )
    nothing_ran = Dev::Plan::BuildEvent::Tally.new(plan: "d3mlabs/plans#1", states: {}, stopped: [ref("dev#2")])
    before_the_key = JSON.parse(tally.json).except("stopped")

    When
    read_back = Dev::Plan::BuildEvent::Tally.from_h(JSON.parse(tally.json))
    read_back_older = Dev::Plan::BuildEvent::Tally.from_h(before_the_key)

    Then
    tally.line(from: DEV) == "tally — built: dev#1 · stopped: dev#2 (worktree: /src/dev/.git/dev/worktrees/2, " \
      "log: /state/dev/plan-builds/20261223T100000Z-ab12/2.log)"
    tally.stopped == [ref("dev#2")]
    JSON.parse(tally.json).values_at("built", "stopped") == [["d3mlabs/dev#1"], ["d3mlabs/dev#2"]]
    nothing_ran.line(from: DEV) == "tally — stopped: dev#2"
    read_back.line(from: DEV) == tally.line(from: DEV)
    read_back.to_h == tally.to_h
    read_back_older.line(from: DEV) == "tally — built: dev#1"
  end

  test "a stopped dispatched driver's tally names the runs it left to GitHub under `continuing`, after `stopped`; the line read back from the stream is the line (dev#1213)" do
    Given "a node built, one whose run GitHub keeps, and a tally written without the key by an earlier dev"
    tally = Dev::Plan::BuildEvent::Tally.new(
      plan: "d3mlabs/plans#1", states: { ref("dev#1") => State::Built, ref("dev#2") => State::Running }, continuing: [ref("dev#2")],
    )
    before_the_key = JSON.parse(tally.json).except("continuing")

    When
    read_back = Dev::Plan::BuildEvent::Tally.from_h(JSON.parse(tally.json))
    read_back_older = Dev::Plan::BuildEvent::Tally.from_h(before_the_key)

    Then
    tally.line(from: DEV) == "tally — built: dev#1 · continuing on GitHub: dev#2"
    tally.continuing == [ref("dev#2")]
    JSON.parse(tally.json).values_at("built", "stopped", "continuing") == [["d3mlabs/dev#1"], [], ["d3mlabs/dev#2"]]
    read_back.line(from: DEV) == tally.line(from: DEV)
    read_back.to_h == tally.to_h
    read_back_older.line(from: DEV) == "tally — built: dev#1"
  end

  test "a failed node whose pass kept no worktree is named bare, its log unnamed on the line: the log sits beside the worktree" do
    Given
    logs = { ref("dev#2") => Pathname("/state/dev/plan-builds/20261223T100000Z-ab12/2.log") }
    tally = Dev::Plan::BuildEvent::Tally.new(plan: "d3mlabs/plans#1", states: { ref("dev#2") => State::Failed }, logs: logs)

    Expect
    tally.line(from: DEV) == "tally — failed: dev#2"
    JSON.parse(tally.json).fetch("logs") == { "d3mlabs/dev#2" => "/state/dev/plan-builds/20261223T100000Z-ab12/2.log" }
  end

  test "every event is a terminal row that hangs under its own column — a state row under its title, a glyph row under its word, the tally under its refs — so a narrow terminal wraps it whole (dev#1152)" do
    Given
    long_title = "The terminal view reads as one frame: a node pass's output nested under the driver's frame"
    pull_request = PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/1160", head: "ai/7")
    state = Dev::Plan::BuildEvent::NodeState.new(
      node: node("dev#7", title: long_title, pull_request: pull_request),
      derived: Dev::Plan::Derivation::Derived.new(state: State::Built), run: nil, external: false,
    )
    dispatched = Dev::Plan::BuildEvent::Dispatched.new(dispatch: dispatch(bases: ["ai/5-base"]), run: nil, dry: false)
    would = Dev::Plan::BuildEvent::Dispatched.new(dispatch: dispatch, run: nil, dry: true)
    check = Dev::Plan::BuildEvent::CheckFinding.new(check: Dev::Plan::Check.new(level: Dev::Plan::Check::Level::Notice, message: "m", ref: nil), plan: "p")
    tally = Dev::Plan::BuildEvent::Tally.new(plan: "d3mlabs/plans#1", states: { ref("dev#1") => State::Built, ref("dev#2") => State::Failed })
    blocked = Dev::Plan::BuildEvent::NodeState.new(
      node: node("dev#7"), derived: Dev::Plan::Derivation::Derived.new(state: State::Blocked, waits_on: [WAIT_ON_SIX]), run: nil, external: false,
    )

    When
    wrapped = state.row(from: DEV).lines(70)

    Then
    state.row(from: DEV).indent == Dev::Plan::StateColumn.new.width + 1 + "dev#7".size + 2
    [dispatched, check].map { |event| event.row(from: DEV).indent } == [2, 2]
    would.row(from: DEV).indent == 0
    tally.row(from: DEV).indent == "tally — ".size
    wrapped == [
      "🛠️ built       dev#7  The terminal view reads as one frame: a node",
      "                      pass's output nested under the driver's frame",
      "  ✋ mergeable   dev#1160  ai/7 —",
      "                           https://github.com/d3mlabs/dev/pull/1160",
    ]
    state.row(from: DEV).lines(nil) == state.line(from: DEV).lines(chomp: true)
    blocked.row(from: DEV).lines(nil) == blocked.line(from: DEV).lines(chomp: true)
  end

  test "a pause event says the flag as the pass read it — #{label} — with the scope and no ref, a glyph row (dev#1225)" do
    Given
    event = Dev::Plan::BuildEvent::Paused.new(plan: "d3mlabs/plans#1", paused: paused)

    Expect
    event.kind == "pause"
    event.paused? == paused
    JSON.parse(event.json) == { "schema" => "dev-plan-build/1", "event" => "pause", "plan" => "d3mlabs/plans#1", "paused" => paused }
    event.line(from: DEV) == line
    event.row(from: DEV).indent == 2

    Where
    label     | paused | line
    "paused"  | true   | "{{i}} paused — every pass derives and reports, nothing dispatched"
    "driving" | false  | "{{i}} driving — the ready nodes dispatch"
  end

  test "a state event lists the node's marks and says whether the hand's `rework` ask is among them — #{label} — read off the node's labels (plans#128)" do
    Given
    derived = Dev::Plan::Derivation::Derived.new(state: State::Built)
    pull_request = PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/9", head: "ai/7", checks: Dev::Plan::PullRequest::Checks::Failure)
    event = Dev::Plan::BuildEvent::NodeState.new(node: node("dev#7", pull_request: pull_request, labels: labels), derived: derived, run: nil, external: false)

    Expect
    JSON.parse(event.json).values_at("marks", "rework_requested") == [marks, requested]

    Where
    label                          | labels                   | marks                | requested
    "the ask"                      | ["rework"]               | ["rework"]           | true
    "the ask among other labels"   | ["ai", "rework", "held"] | ["held", "rework"]   | true
    "no ask"                       | ["ai", "failed"]         | ["failed"]           | false
    "no label"                     | []                       | []                   | false
  end

  test "a rework event says the ask dropped and why — #{label} — a glyph row with the node's ref and plan (dev#1334; plans#128)" do
    Given
    event = Dev::Plan::BuildEvent::ReworkDropped.new(node: node("dev#7", pull_request: pull_request))

    Expect
    event.kind == "rework"
    JSON.parse(event.json) == {
      "schema" => "dev-plan-build/1", "event" => "rework", "ref" => "d3mlabs/dev#7", "plan" => "d3mlabs/plans#1", "dropped" => true,
      "pr" => pr_url, "standing" => standing,
    }
    event.line(from: DEV) == line
    event.row(from: DEV).indent == 2

    Where
    label           | pull_request | pr_url | standing | line
    "a base"        | PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/9", head: "ai/7") | "https://github.com/d3mlabs/dev/pull/9" | "mergeable" | "{{i}} rework of dev#7 dropped — its PR is mergeable — https://github.com/d3mlabs/dev/pull/9"
    "a pending PR"  | PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/9", head: "ai/7", checks: Dev::Plan::PullRequest::Checks::Pending) | "https://github.com/d3mlabs/dev/pull/9" | "pending" | "{{i}} rework of dev#7 dropped — its PR is pending — https://github.com/d3mlabs/dev/pull/9"
    "a merged PR"   | PlanPullRequests.pull_request(url: "https://github.com/d3mlabs/dev/pull/9", head: "ai/7", merged: true) | nil | nil | "{{i}} rework of dev#7 dropped — it has no open PR"
    "no PR"         | nil | nil | nil | "{{i}} rework of dev#7 dropped — it has no open PR"
  end

  # plans#136: the pass's cost, the hour's remaining and reset on the
  # stream in UTC to the second, as `wait` says its instant; the caption
  # — the log's line and the board's footer — counts in thousands and
  # says the reset by the wall clock.
  test "a budget event says the pass's cost, the remaining and the reset, with the scope and no ref; its caption is the footer's line" do
    Given
    resets_at = Time.utc(2026, 12, 29, 16, 34, 7)
    budget = Dev::Plan::ReadMeter::Budget.new(cost: 31, remaining: 4120, resets_at: resets_at)
    event = Dev::Plan::BuildEvent::Budget.new(plan: "d3mlabs/plans#1", budget: budget)
    caption = "budget 4,120 left · this pass 31 · resets #{resets_at.getlocal.strftime("%H:%M")}"

    When
    read_back = Dev::Plan::BuildEvent::Budget.from_h(JSON.parse(event.json))

    Then
    event.kind == "budget"
    JSON.parse(event.json) == {
      "schema" => "dev-plan-build/1", "event" => "budget", "plan" => "d3mlabs/plans#1", "cost" => 31, "remaining" => 4120,
      "resets_at" => "2026-12-29T16:34:07Z"
    }
    event.caption == caption
    event.line(from: DEV) == "{{i}} #{caption}"
    event.row(from: DEV).indent == 2
    read_back.to_h == event.to_h
    read_back.caption == caption
  end

  # plans#136: the tick stretched to what the remainder affords, with the
  # reset the pacing holds to, on the stream in UTC to the second; the
  # caption — the footer's word — says the tick in the operator's units.
  test "a paced event says the tick and the reset, with the scope and no ref; its caption is the footer's word" do
    Given
    resets_at = Time.utc(2026, 12, 29, 16, 34, 7)
    event = Dev::Plan::BuildEvent::Paced.new(plan: "d3mlabs/plans#1", tick: 240, resets_at: resets_at)

    When
    read_back = Dev::Plan::BuildEvent::Paced.from_h(JSON.parse(event.json))

    Then
    event.kind == "paced"
    event.tick == 240
    JSON.parse(event.json) == { "schema" => "dev-plan-build/1", "event" => "paced", "plan" => "d3mlabs/plans#1", "tick" => 240, "resets_at" => "2026-12-29T16:34:07Z" }
    event.caption == "paced 4 m"
    event.line(from: DEV) == "{{i}} paced 4 m — until the reset at #{resets_at.getlocal.strftime("%H:%M")}"
    event.row(from: DEV).indent == 2
    read_back.to_h == event.to_h
    read_back.caption == "paced 4 m"
  end

  test "a paced tick of #{tick} s reads `paced #{duration}`" do
    Expect
    Dev::Plan::BuildEvent::Paced.new(plan: "d3mlabs/plans#1", tick: tick, resets_at: Time.utc(2026, 12, 29, 16, 34, 7)).caption == "paced #{duration}"

    Where
    tick | duration
    45   | "45 s"
    60   | "1 m"
    240  | "4 m"
    247  | "4 m 7 s"
    3600 | "60 m"
  end

  test "a budget's counts are grouped by thousands: #{points} reads #{grouped}" do
    Given
    budget = Dev::Plan::ReadMeter::Budget.new(cost: points, remaining: points, resets_at: Time.utc(2026, 12, 29, 16, 34, 7))

    Expect
    Dev::Plan::BuildEvent::Budget.new(plan: "d3mlabs/plans#1", budget: budget).caption.start_with?("budget #{grouped} left · this pass #{grouped} ·")

    Where
    points    | grouped
    0         | "0"
    999       | "999"
    1_000     | "1,000"
    5_000     | "5,000"
    1_234_567 | "1,234,567"
  end
end
