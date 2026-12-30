# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/fake_plan_store"

transform!(RSpock::AST::Transformation)
class Dev::Plan::ChecksTest < Minitest::Test
  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/plans")
  end

  # A templated body; a lambda since Where cells evaluate at class level.
  BODY = ->(title, **options) { FakePlanStore.templated_body(title: title, **options) }

  # The findings of checking `root`'s reach, as "level ref: message" lines.
  def findings(store, root, deep: false)
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref(root), deep: deep)
    Dev::Plan::Checks.new(reach: reach).call.map(&:to_s)
  end

  # A valid split plan: the root Provides two contracts, one child each,
  # the second consuming the first across a blocked_by edge.
  def valid_store
    FakePlanStore.new
      .add("plans#1", title: "Plan", body: BODY.call("Plan", provides: ["`port` — the port", "`adapter` — the adapter"]))
      .add("dev#1", title: "Port", parent: "plans#1", body: BODY.call("Port", provides: ["`port` — the port"]))
      .add("dev#2", title: "Adapter", parent: "plans#1", blocked_by: ["dev#1"],
        body: BODY.call("Adapter", provides: ["`adapter` — the adapter"], consumes: ["`port` — dev#1"]))
  end

  test "a valid split plan passes with no finding" do
    Expect
    findings(valid_store, "plans#1") == []
  end

  test "Target repos naming the plan's own repo with no child there is no finding: the root is there already" do
    Given
    store = valid_store.add(
      "plans#1", title: "Plan",
      body: BODY.call("Plan", provides: ["`port` — p", "`adapter` — a"]).sub("# Plan\n", "# Plan\n\nTarget repos: d3mlabs/plans, d3mlabs/dev\n"),
    )

    Expect
    findings(store, "plans#1") == []
  end

  test "a Subtasks section without the marker is prose, a fenced yaml block in it included: no stage is read off it (dev#1262)" do
    Given "a root whose Subtasks holds the fenced yaml the July split wrote"
    store = valid_store.add(
      "plans#1", title: "Plan",
      body: BODY.call("Plan", provides: ["`port` — p", "`adapter` — a"], extra: "## Subtasks\n\n```yaml\n- a\n```\n"),
    )

    Expect
    findings(store, "plans#1") == []
  end

  test "a Provides entry whose code span is not leading is one failure naming the line — never a guessed name reported as unrealized" do
    Given "a root entry written as prose with a code span mid-text, and a child carrying the name the old parser would have guessed"
    store = valid_store
      .add("plans#1", title: "Plan", body: BODY.call("Plan", provides: ["`port` — the port", "`adapter` — the adapter", "ai-flow delegation — `/build` → dev"]))
      .add("dev#3", title: "Build", parent: "plans#1", body: BODY.call("Build", provides: ["`/build` — the verb"]))

    When
    found = findings(store, "plans#1")

    Then
    found.include?("failure d3mlabs/plans#1: Provides entry \"ai-flow delegation — `/build` → dev\" has no leading `name` — write it as `name` — what it is")
    found.none? { |finding| finding.include?("Provides `/build` is realized by no child") }
    found.none? { |finding| finding.include?("Provides `ai-flow delegation` is realized by no child") }
  end

  test "#{label} is a failure" do
    Given
    store = valid_store
    mutate.call(store)

    Expect
    findings(store, "plans#1").include?(expected)

    Where
    label | mutate | expected
    "a staged Subtasks section" | ->(s) { s.add("plans#1", title: "Plan", body: BODY.call("Plan", provides: ["`port` — p", "`adapter` — a"], extra: "## Subtasks\n<!-- dev-plan:subtasks staged -->\n- a: A — repo d3mlabs/dev\n")) } | "failure d3mlabs/plans#1: a staged `## Subtasks` section is not applied — `dev plan split d3mlabs/plans#1 --apply` applies it, or delete the section"
    "a Target repos entry no child routes to" | ->(s) { s.add("plans#1", title: "Plan", body: BODY.call("Plan", provides: ["`port` — p", "`adapter` — a"]).sub("# Plan\n", "# Plan\n\nTarget repos: d3mlabs/dev, d3mlabs/ai-flow\n")) } | "failure d3mlabs/plans#1: Target repos names d3mlabs/ai-flow, which no child routes to — split it first"
    "a templated node with an empty goal" | ->(s) { s.add("dev#1", title: "Port", parent: "plans#1", body: BODY.call("Port", provides: ["`port` — p"], goal: "")) } | "failure d3mlabs/dev#1: its Problem / Opportunity section is empty"
    "a templated node with empty Success criteria" | ->(s) { s.add("dev#1", title: "Port", parent: "plans#1", body: BODY.call("Port", provides: ["`port` — p"], success: "")) } | "failure d3mlabs/dev#1: its Success criteria are empty"
    "a templated node with an empty Provides" | ->(s) { s.add("dev#1", title: "Port", parent: "plans#1", body: BODY.call("Port", provides: [])) } | "failure d3mlabs/dev#1: its Provides is empty"
    "a Consumes entry with no code span" | ->(s) { s.add("dev#2", title: "Adapter", parent: "plans#1", blocked_by: ["dev#1"], body: BODY.call("Adapter", provides: ["`adapter` — a"], consumes: ["the port — dev#1"])) } | "failure d3mlabs/dev#2: Consumes entry \"the port — dev#1\" has no leading `name` — write it as `name` — <ref>"
    "a Consumes entry naming an issue with no blocked_by edge" | ->(s) { s.add("dev#2", title: "Adapter", parent: "plans#1", body: BODY.call("Adapter", provides: ["`adapter` — a"], consumes: ["`port` — dev#1"])) } | "failure d3mlabs/dev#2: Consumes `port` names d3mlabs/dev#1 with no blocked_by edge to it"
    "a Consumes entry matching no Provides of its target" | ->(s) { s.add("dev#2", title: "Adapter", parent: "plans#1", blocked_by: ["dev#1"], body: BODY.call("Adapter", provides: ["`adapter` — a"], consumes: ["`socket` — dev#1"])) } | "failure d3mlabs/dev#2: Consumes `socket` matches no Provides entry of d3mlabs/dev#1"
    "a Consumes entry naming an opaque issue" | ->(s) { s.add("dev#1", title: "Port", parent: "plans#1") } | "failure d3mlabs/dev#2: Consumes `port` names d3mlabs/dev#1, an opaque issue with no Provides to match"
    "a Consumes entry naming two opaque issues" | ->(s) { s.add("dev#1", title: "Port", parent: "plans#1").add("dev#4", title: "Other", parent: "plans#1").add("dev#2", title: "Adapter", parent: "plans#1", blocked_by: ["dev#1", "dev#4"], body: BODY.call("Adapter", provides: ["`adapter` — a"], consumes: ["`port` — dev#1, dev#4"])) } | "failure d3mlabs/dev#2: Consumes `port` names d3mlabs/dev#1, d3mlabs/dev#4, opaque issues with no Provides to match"
    "a Consumes entry with no ref and no edge" | ->(s) { s.add("dev#2", title: "Adapter", parent: "plans#1", body: BODY.call("Adapter", provides: ["`adapter` — a"], consumes: ["`port` — from somewhere"])) } | "failure d3mlabs/dev#2: Consumes `port` names no issue and the node has no blocked_by edge"
    "a root Provides entry no child realizes" | ->(s) { s.add("plans#1", title: "Plan", body: BODY.call("Plan", provides: ["`port` — p", "`adapter` — a", "`docs` — d"])) } | "failure d3mlabs/plans#1: Provides `docs` is realized by no child"
    "a sink whose Provides realizes no root entry" | ->(s) { s.add("dev#3", title: "Extra", parent: "plans#1", body: BODY.call("Extra", provides: ["`extra` — e"])) } | "failure d3mlabs/dev#3: is a sink (no sibling waits on it) whose Provides realizes no root Provides entry"
    "an Amends entry without its done mark" | ->(s) { s.add("dev#1", title: "Port", parent: "plans#1", body: BODY.call("Port", provides: ["`port` — p"], extra: "### Amends\n\n- plans#104 § states — add busy\n")) } | "failure d3mlabs/dev#1: `### Amends` entry \"plans#104 § states — add busy\" lacks its (done <date>) mark — make the edit, then mark it"
    "a manual node naming neither a command nor an end state" | ->(s) { s.add("dev#3", title: "Flip", parent: "plans#1", labels: ["manual"], assignees: ["me"], body: "# Flip\n\nSomeone does it.\n") } | "failure d3mlabs/dev#3: is manual and names neither a command nor an observable end state"
    "a child routed outside Target repos" | ->(s) { s.add("plans#1", title: "Plan", body: BODY.call("Plan", provides: ["`port` — p", "`adapter` — a"]).sub("# Plan\n", "# Plan\n\nTarget repos: d3mlabs/ai-flow\n")) } | "failure d3mlabs/dev#1: is routed outside d3mlabs/plans#1's Target repos (d3mlabs/ai-flow)"
    "a blocked_by cycle" | ->(s) { s.add("dev#1", title: "Port", parent: "plans#1", blocked_by: ["dev#2"], body: BODY.call("Port", provides: ["`port` — p"])) } | "failure: blocked_by cycle: d3mlabs/dev#1 → d3mlabs/dev#2 → d3mlabs/dev#1"
  end

  test "#{label} is a notice" do
    Given
    store = valid_store
    mutate.call(store)

    Expect
    findings(store, "plans#1").include?(expected)

    Where
    label | mutate | expected
    "an opaque node" | ->(s) { s.add("dev#3", title: "Chore", parent: "plans#1", body: "# Chore\n\nDo it.\n") } | "notice d3mlabs/dev#3: is opaque (no `### Scope` subsections) — no contract to check"
    "a node reading as a plan-body edit" | ->(s) { s.add("dev#3", title: "Amend plans#104", parent: "plans#1", body: "# Amend plans#104\n\nAdd busy.\n") } | "notice d3mlabs/dev#3: reads as editing a plan body — a spec edit is an `### Amends` entry, not a node"
    "a leaf with several Provides and a human Rollout step" | ->(s) { s.add("dev#2", title: "Adapter", parent: "plans#1", blocked_by: ["dev#1"], body: BODY.call("Adapter", provides: ["`adapter` — a", "`more` — m"], consumes: ["`port` — dev#1"], extra: "### Rollout\n\n1. Ship. 2. *(human)* flips.\n")) } | "notice d3mlabs/dev#2: lists several Provides entries and a human step in its Rollout — it may want a split; one PR is a legitimate answer"
    "a manual node with no assignee" | ->(s) { s.add("dev#3", title: "Flip", parent: "plans#1", labels: ["manual"], body: "# Flip\n\nRun `gh label add held`.\n") } | "notice d3mlabs/dev#3: is manual and has no assignee"
    "an edge to an issue outside the plan" | ->(s) { s.add("plans#9", title: "Other").add("ai-flow#4", title: "Elsewhere", parent: "plans#9").add("dev#1", title: "Port", parent: "plans#1", blocked_by: ["ai-flow#4"], body: BODY.call("Port", provides: ["`port` — p"])) } | "notice d3mlabs/dev#1: waits on d3mlabs/ai-flow#4 outside d3mlabs/plans#1 (plan d3mlabs/plans#9) — an external blocker"
    "a node closed as completed with no PR" | ->(s) { s.add("dev#1", title: "Port", parent: "plans#1", closure: Dev::Plan::Closure::Completed, body: BODY.call("Port", provides: ["`port` — p"])) } | "notice d3mlabs/dev#1: was closed as completed with no PR — a human did it"
    "an edge no Consumes entry rides, on a node that names its other waits" | ->(s) { s.add("dev#4", title: "Other", parent: "plans#1", body: BODY.call("Other", provides: ["`other` — o"])).add("dev#2", title: "Adapter", parent: "plans#1", blocked_by: ["dev#1", "dev#4"], body: BODY.call("Adapter", provides: ["`adapter` — a"], consumes: ["`port` — dev#1"])) } | "notice d3mlabs/dev#2: waits on d3mlabs/dev#4, which no Consumes entry names — write the entry or drop the edge"
  end

  test "an edge is ridden by a Consumes entry that names it, or by a ref-less one its target's Provides matches; a node with no Consumes entry waits by edge unremarked" do
    Given
    store = valid_store
    store.add("dev#4", title: "Other", parent: "plans#1", body: BODY.call("Other", provides: ["`other` — o"]))
    store.add("dev#2", title: "Adapter", parent: "plans#1", blocked_by: ["dev#1", "dev#4"], body: BODY.call("Adapter", provides: ["`adapter` — a"], consumes: ["`port` — dev#1", "`other` — the other, wherever it lands"]))
    store.add("dev#5", title: "Gate", parent: "plans#1", blocked_by: ["dev#1", "dev#4"], body: BODY.call("Gate", provides: ["`gate` — g"], consumes: []))

    Expect
    findings(store, "plans#1").none? { |finding| finding.include?("no Consumes entry names") }
  end

  test "a node closed as not planned is out of the split: its Provides realizes nothing and it is no sink" do
    Given "an extra sink closed as not planned, and the adapter's only realizer closed as not planned"
    store = valid_store
      .add("dev#3", title: "Extra", parent: "plans#1", closure: Dev::Plan::Closure::NotPlanned, body: BODY.call("Extra", provides: ["`extra` — e"]))
      .add("dev#2", title: "Adapter", parent: "plans#1", blocked_by: ["dev#1"], closure: Dev::Plan::Closure::NotPlanned,
        body: BODY.call("Adapter", provides: ["`adapter` — the adapter"], consumes: ["`port` — dev#1"]))

    When
    found = findings(store, "plans#1")

    Then
    found.none? { |finding| finding.start_with?("failure d3mlabs/dev#3") }
    found.include?("failure d3mlabs/plans#1: Provides `adapter` is realized by no child")
  end

  test "an issue the caller cannot read is a failure naming it; the root's hidden sub-issue count is a failure too" do
    Given
    store = valid_store.add("dev#2", title: "Adapter", parent: "plans#1", blocked_by: ["dev#1", "other/private#3"],
      body: BODY.call("Adapter", provides: ["`adapter` — a"], consumes: ["`port` — dev#1"]))

    Expect
    findings(store, "plans#1").include?("failure other/private#3: cannot be read: other/private#3 cannot be read")
  end

  test "an opaque plan (no Scope) is reported, not failed: until dev#1071's template lands bodies are opaque" do
    Given
    store = FakePlanStore.new.add("plans#1", title: "Plan").add("dev#1", title: "Bug", parent: "plans#1")

    When
    lines = findings(store, "plans#1")

    Then
    lines == [
      "notice d3mlabs/plans#1: is opaque (no `### Scope` subsections) — no contract to check",
      "notice d3mlabs/dev#1: is opaque (no `### Scope` subsections) — no contract to check",
    ]
  end

  test "a wait on a node of a sub-plan beneath the plan is the plan's own order, not an external blocker" do
    Given "a plan whose leaf waits on a node two sub-plans down, and on a node of another plan"
    store = FakePlanStore.new
      .add("plans#1", title: "Plan")
      .add("plans#2", title: "Sub", parent: "plans#1")
      .add("plans#3", title: "Deeper", parent: "plans#2")
      .add("dev#1", title: "Inner", parent: "plans#3")
      .add("plans#9", title: "Other")
      .add("dev#4", title: "Elsewhere", parent: "plans#9")
      .add("dev#2", title: "Leaf", parent: "plans#1", blocked_by: ["dev#1", "dev#4"])

    When
    lines = findings(store, "plans#1")

    Then "the inner node draws no notice; the other plan's node does"
    lines.none? { |line| line.include?("waits on d3mlabs/dev#1") }
    lines.include?("notice d3mlabs/dev#2: waits on d3mlabs/dev#4 outside d3mlabs/plans#1 (plan d3mlabs/plans#9) — an external blocker")
  end

  test "deep checks each sub-plan once, though it is a node of its parent and a root of its own" do
    Given
    store = FakePlanStore.new
      .add("plans#1", title: "Plan")
      .add("plans#2", title: "Sub", parent: "plans#1")
      .add("dev#1", title: "Leaf", parent: "plans#2")

    Expect
    findings(store, "plans#1", deep: true).count { |line| line.start_with?("notice d3mlabs/plans#2:") } == 1
    findings(store, "plans#1").none? { |line| line.start_with?("notice d3mlabs/dev#1:") }
  end

  test "a Check is a value with a level, an optional ref and a message" do
    Given
    check = Dev::Plan::Check.new(level: Dev::Plan::Check::Level::Failure, ref: ref("dev#1"), message: "broken")

    Expect
    check.failure?
    check.to_s == "failure d3mlabs/dev#1: broken"
    check == Dev::Plan::Check.new(level: Dev::Plan::Check::Level::Failure, ref: ref("dev#1"), message: "broken")
    !Dev::Plan::Check.new(level: Dev::Plan::Check::Level::Notice, ref: nil, message: "hm").failure?
    Dev::Plan::Check.new(level: Dev::Plan::Check::Level::Notice, ref: nil, message: "hm").to_s == "notice: hm"
  end
end
