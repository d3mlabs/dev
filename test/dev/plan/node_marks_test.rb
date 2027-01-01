# typed: false
# frozen_string_literal: true

require "pathname"
require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::NodeMarksTest < Minitest::Test
  PLAN = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 104)
  NODE = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: 1075)
  RUN = "https://github.com/d3mlabs/dev/actions/runs/50431127744"
  DRIVER_RUN = "https://github.com/d3mlabs/plans/actions/runs/50431090212"
  DRIVER = Dev::Plan::DriverIdentity.new(login: "d3mlabs-buildhost")

  def node
    Dev::Plan::Node.new(ref: NODE, title: "Build node", body: Dev::Plan::Body.parse("# Build node\n", owner_repo: "d3mlabs/dev"))
  end

  REQUESTER = Dev::Plan::Requester.new(logins: ["JPDuchesne"])

  def job(run_url: RUN, driver_run: DRIVER_RUN, model: nil, driver_ref: nil, driver: DRIVER, requester: REQUESTER)
    Dev::Plan::NodeJob.new(
      plan: PLAN, node: NODE, bases: [], requester: requester, driver: driver, dispatch_id: "20261219T091502Z-7f3a", model: model,
      driver_run: driver_run, run_url: run_url, summary_path: nil, driver_ref: driver_ref,
    )
  end

  test "the start comment is a four-line blockquote: this run and dispatch id, the driver's command on the plan with its run, the requester and the identity driven as (plans#139), both in backticks" do
    Expect
    Dev::Plan::NodeMarks.new(job: job, node: node).start_comment == <<~TEXT.strip
      > ⏳ Building – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a
      > 🎮 Driven by `dev plan build 104` on [`d3mlabs/plans#104`](https://github.com/d3mlabs/plans/issues/104) – ⚙️ [workflow run](#{DRIVER_RUN})
      > 🗣️ Requested by `@JPDuchesne`
      > 🪪 Driver `@d3mlabs-buildhost`
    TEXT
  end

  test "a requester of several logins (dev#1298) is named whole on the start comment, each in backticks, and mentioned whole in the PR body" do
    Given
    several = job(requester: Dev::Plan::Requester.new(logins: ["JPDuchesne", "pat"]))
    stamp = Dev::Plan::BuildStamp.new(node: NODE, base: "abc1234", model: "acme-mini", parent_synced_at: "2026-12-19T09:15:02Z")

    Expect
    Dev::Plan::NodeMarks.new(job: several, node: node).start_comment.lines.fetch(2).strip == "> 🗣️ Requested by `@JPDuchesne`, `@pat`"
    Dev::Plan::NodeMarks.new(job: several, node: node).pull_request_body(stamp).lines.fetch(2).strip == "Requested by @JPDuchesne, @pat."
  end

  test "a laptop driver has no run: line 2 names the driver's machine — the requester may be a human who ran nothing (dev#1298); a local pass has no run of its own either" do
    Expect
    Dev::Plan::NodeMarks.new(job: job(driver_run: nil), node: node).start_comment.lines.fetch(1).strip ==
      "> 🎮 Driven by `dev plan build 104` on d3mlabs-buildhost's machine"
    Dev::Plan::NodeMarks.new(job: job(run_url: nil, driver_run: nil, model: "acme-mini", driver: Dev::Plan::DriverIdentity.new(login: "JPDuchesne")), node: node)
      .start_comment == <<~TEXT.strip
      > ⏳ Building – on JPDuchesne's machine · dispatch 20261219T091502Z-7f3a
      > 🎮 Driven by `dev plan build 104 --model acme-mini` on JPDuchesne's machine
      > 🗣️ Requested by `@JPDuchesne`
      > 🪪 Driver `@JPDuchesne`
    TEXT
  end

  test "a local job's driver line names the ref the operator typed, with --local" do
    Expect
    Dev::Plan::NodeMarks.new(job: job(run_url: nil, driver_run: nil, driver_ref: "dev#1078"), node: node).start_comment.lines.fetch(1).strip ==
      "> 🎮 Driven by `dev plan build dev#1078 --local` on d3mlabs-buildhost's machine"
  end

  test "the start comment mentions nobody: the requester's and the driver's logins are in backticks, never bare" do
    Expect
    !Dev::Plan::NodeMarks.new(job: job, node: node).start_comment.match?(/(?<!`)@(JPDuchesne|d3mlabs-buildhost)/)
  end

  test "the built mark takes the start comment's first line with the PR's URL under it; the completed mark is the first line alone, and no mark says not planned" do
    Given
    marks = Dev::Plan::NodeMarks.new(job: job, node: node)

    Expect
    marks.built_comment("https://github.com/d3mlabs/dev/pull/1117") == <<~TEXT.strip
      > ✅ Built – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a
      > https://github.com/d3mlabs/dev/pull/1117
    TEXT
    marks.completed_comment == "> ✅ Closed as completed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a"
    !Dev::Plan::NodeMarks.const_defined?(:NOT_PLANNED)
    !Dev::Plan::NodeMarks.method_defined?(:not_planned_comment)
    Dev::Plan::NodeMarks.new(job: job(run_url: nil), node: node).built_comment("https://github.com/d3mlabs/dev/pull/1117").lines.first.strip ==
      "> ✅ Built – on d3mlabs-buildhost's machine · dispatch 20261219T091502Z-7f3a"
  end

  test "the failure comment takes the start comment's shape with the reason's first line and the worktree the pass kept" do
    Given
    marks = Dev::Plan::NodeMarks.new(job: job, node: node)

    Expect
    marks.failed_comment("the agent stopped without completing (refusal)\nmore detail") == <<~TEXT.strip
      > ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a
      > the agent stopped without completing (refusal)
    TEXT
    marks.failed_comment("the push was refused\n", worktree: Pathname("/work/.git/dev/worktrees/1073")) == <<~TEXT.strip
      > ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a
      > the push was refused
      > worktree: /work/.git/dev/worktrees/1073
    TEXT
    marks.failed_comment("", worktree: Pathname("/work/.git/dev/worktrees/1073")) == <<~TEXT.strip
      > ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a
      > worktree: /work/.git/dev/worktrees/1073
    TEXT
    marks.failed_comment("") == "> ❌ Failed – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a"
  end

  # dev#1333: a rework's marks. The start says Reworking; the built mark
  # keeps its shape with what the rebase came to under the PR's line.
  test "a rework job's start comment says ⏳ Reworking, the driver line naming --rework" do
    Given
    rework = Dev::Plan::NodeJob.local(
      plan: PLAN, node: NODE, requester: REQUESTER, driver: Dev::Plan::DriverIdentity.new(login: "JPDuchesne"), driver_ref: "dev#1075",
      dispatch_id: "20261219T091502Z-7f3a", rework: true,
    )

    Expect
    Dev::Plan::NodeMarks.new(job: rework, node: node).start_comment == <<~TEXT.strip
      > ⏳ Reworking – on JPDuchesne's machine · dispatch 20261219T091502Z-7f3a
      > 🎮 Driven by `dev plan build dev#1075 --local --rework` on JPDuchesne's machine
      > 🗣️ Requested by `@JPDuchesne`
      > 🪪 Driver `@JPDuchesne`
    TEXT
  end

  test "Rebased#line reads `rebased onto <base> cleanly` for no conflicts, and counts the conflicts resolved with their paths otherwise — #{conflicts.size} of them" do
    Expect
    Dev::Plan::NodeMarks::Rebased.new(base: "main", conflicts: conflicts).line == line

    Where
    conflicts                         | line
    []                                | "rebased onto main cleanly"
    ["lib/a.rb"]                      | "rebased onto main — 1 conflict resolved (lib/a.rb)"
    ["lib/a.rb", "test/a_test.rb"]    | "rebased onto main — 2 conflicts resolved (lib/a.rb, test/a_test.rb)"
  end

  test "Rebased#line of a rebase alone ends on `no agent turn` — the reader of the ✅ mark sees no model touched the branch (dev#1378)" do
    Expect
    Dev::Plan::NodeMarks::Rebased.new(base: "main", conflicts: [], agent_turn: false).line == "rebased onto main cleanly — no agent turn"
    Dev::Plan::NodeMarks::Rebased.new(base: "main", conflicts: []).agent_turn
  end

  test "a built mark with what the rebase came to carries its line under the PR's; with a workflow patch too, the patch's line and section follow it" do
    Given
    marks = Dev::Plan::NodeMarks.new(job: job, node: node)
    rebased = Dev::Plan::NodeMarks::Rebased.new(base: "main", conflicts: ["lib/a.rb"])
    patch = Dev::Plan::WorkflowsPatch.new(diff: "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n+on: push\n")

    Expect
    marks.built_comment("https://github.com/d3mlabs/dev/pull/1117", rebased: rebased) == <<~TEXT.strip
      > ✅ Built – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a
      > https://github.com/d3mlabs/dev/pull/1117
      > rebased onto main — 1 conflict resolved (lib/a.rb)
    TEXT
    marks.built_comment("https://github.com/d3mlabs/dev/pull/1117", patch: patch, rebased: rebased).lines.map(&:chomp).take(4) == [
      "> ✅ Built – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a",
      "> https://github.com/d3mlabs/dev/pull/1117",
      "> rebased onto main — 1 conflict resolved (lib/a.rb)",
      "> 🧩 Workflow patch – the changes under `.github/workflows/` await an operator: `dev plan apply-workflows https://github.com/d3mlabs/dev/pull/1117`",
    ]
  end

  test "the completion comment carries the agent's `Complete:` reason under the ➖ mark" do
    Given
    marks = Dev::Plan::NodeMarks.new(job: job, node: node)

    Expect
    marks.completion_comment("the verb exists — dev#1200 shipped it.") == <<~TEXT.strip
      > ➖ No changes – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a

      the verb exists — dev#1200 shipped it.
    TEXT
  end

  # ai-flow's `/build` rebases a PR from the fork point its own marker
  # records — `<!-- ai-flow:build #n base:<sha> -->` — else from the
  # merge-base with the base, which for a branch cut on a dependency's
  # head falls below the dependency's commits once that dependency was
  # rebased: the squash then folds the dependency into the branch and
  # takes its message (dev#1189). The pass writes that marker too.
  test "a built mark with a workflow patch names `apply-workflows` on its third line and carries the patch's section under the blockquote (dev#1181)" do
    Given
    marks = Dev::Plan::NodeMarks.new(job: job, node: node)
    patch = Dev::Plan::WorkflowsPatch.new(diff: "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n+on: push\n")

    Expect
    marks.built_comment("https://github.com/d3mlabs/dev/pull/1117", patch: patch) == <<~TEXT.strip
      > ✅ Built – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a
      > https://github.com/d3mlabs/dev/pull/1117
      > 🧩 Workflow patch – the changes under `.github/workflows/` await an operator: `dev plan apply-workflows https://github.com/d3mlabs/dev/pull/1117`

      #{patch.section}
    TEXT
  end

  test "a patch past the comment's 65,536 characters leaves a mark saying so, its size named, and no truncated patch" do
    Given
    marks = Dev::Plan::NodeMarks.new(job: job, node: node)
    patch = Dev::Plan::WorkflowsPatch.new(diff: "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n#{"+x\n" * 22_000}")

    When
    comment = marks.built_comment("https://github.com/d3mlabs/dev/pull/1117", patch: patch)

    Then
    comment == <<~TEXT.strip
      > ✅ Built – ⚙️ [workflow run](#{RUN}) · dispatch 20261219T091502Z-7f3a
      > https://github.com/d3mlabs/dev/pull/1117
      > 🧩 Workflow patch – the changes under `.github/workflows/` (66065 characters) exceed what a comment holds; the patch is in the job log — rebuild the node with `dev plan build-node … --local`, or apply it by hand
    TEXT
    Dev::Plan::WorkflowsPatch.in_comment(comment).nil?
  end

  test "a PR body for a pass that withheld a workflow patch says so and points at the comment, above the `Closes`; the stamp still parses" do
    Given
    stamp = Dev::Plan::BuildStamp.new(node: NODE, base: "abc1234", model: "acme-mini", parent_synced_at: "2026-12-19T09:15:02Z")
    marks = Dev::Plan::NodeMarks.new(job: job, node: node)
    comment_url = "https://github.com/d3mlabs/dev/issues/1075#issuecomment-9"

    When
    body = marks.pull_request_body(stamp, patch_comment_url: comment_url)

    Then
    body == <<~BODY
      Implements https://github.com/d3mlabs/dev/issues/1075.

      Requested by @JPDuchesne.

      🧩 The changes under `.github/workflows/` await an operator's push — `dev plan apply-workflows` on this PR; the patch is in #{comment_url}.
      <!-- dev-plan:workflows-patch #{comment_url} -->

      Closes d3mlabs/dev#1075

      #{stamp}
      <!-- ai-flow:build #1075 base:abc1234 -->
    BODY
    Dev::Plan::BuildStamp.parse(body) == stamp
    Dev::Plan::WorkflowsPatch.pointed_comment(body) == comment_url
  end

  test "the PR body implements the node, names the requester, closes the node and ends in the stamp and ai-flow's fork-point marker" do
    Given
    stamp = Dev::Plan::BuildStamp.new(node: NODE, base: "abc1234", model: "acme-mini", parent_synced_at: "2026-12-19T09:15:02Z")
    marks = Dev::Plan::NodeMarks.new(job: job, node: node)

    Expect
    marks.pull_request_title == "Build node"
    marks.pull_request_body(stamp) == <<~BODY
      Implements https://github.com/d3mlabs/dev/issues/1075.

      Requested by @JPDuchesne.

      Closes d3mlabs/dev#1075

      #{stamp}
      <!-- ai-flow:build #1075 base:abc1234 -->
    BODY
    Dev::Plan::BuildStamp.parse(marks.pull_request_body(stamp)) == stamp
  end

  test "the job summary carries the result line, the model, the base, the parent's synced_at and the dispatch id" do
    Given
    stamp = Dev::Plan::BuildStamp.new(node: NODE, base: "abc1234", model: nil, parent_synced_at: "2026-12-19T09:15:02Z")

    Expect
    Dev::Plan::NodeMarks.new(job: job, node: node).job_summary(stamp, result: "opened https://github.com/d3mlabs/dev/pull/9") == <<~SUMMARY
      ### `dev plan build-node d3mlabs/plans#104 d3mlabs/dev#1075`

      - opened https://github.com/d3mlabs/dev/pull/9
      - model: `unreported by the provider`
      - base: `abc1234`
      - parent `synced_at`: `2026-12-19T09:15:02Z`
      - dispatch: `20261219T091502Z-7f3a`
    SUMMARY
  end

  test "the job summary of a rebase alone says so on its model line — the record of the run tells a pass with no model from one whose provider kept quiet (dev#1378)" do
    Given
    stamp = Dev::Plan::BuildStamp.new(node: NODE, base: "abc1234", model: nil, parent_synced_at: nil)

    Expect
    Dev::Plan::NodeMarks.new(job: job, node: node).job_summary(stamp, result: "reworked https://github.com/d3mlabs/dev/pull/9", rebase_alone: true) == <<~SUMMARY
      ### `dev plan build-node d3mlabs/plans#104 d3mlabs/dev#1075`

      - reworked https://github.com/d3mlabs/dev/pull/9
      - model: `none — a rebase alone, no agent turn`
      - base: `abc1234`
      - parent `synced_at`: `none`
      - dispatch: `20261219T091502Z-7f3a`
    SUMMARY
  end
end
