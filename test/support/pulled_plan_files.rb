# typed: false
# frozen_string_literal: true

require "pathname"
require "dev/plan"
require "support/fake_plan_store"
require "support/plan_pull_requests"

# The pulled plan files a board derives its rows from (dev#1280; plans#135,
# *the model is the plan's pulled files behind the store port*): a plan
# as GitHub holds it, in a FakePlanStore, written under a checkout's
# `.cursor/plans/` through `ReachMirror` — the writer the driver's pass
# refreshes them with — so a `LocalStore` over the directory reads what
# the driver would have left. `board_plan` is the plan the board tests
# share, the one `BoardStreamFixtures#parent_stream` speaks: a leaf with
# a PR, a sub-plan of two nodes, and a blocker in another plan; a
# `--reach` build lists the blocker too.
module PulledPlanFiles
  DEMO = "d3mlabs/demo"
  # What the fake store stamps every issue with: the sync point the files record.
  UPDATED_AT = "2026-12-19T09:00:00Z"
  # The login the board's driver drives as, and each plan root's assignee:
  # the nodes inherit it, so the driver starts them (plans#139, dev#1295).
  DRIVER_LOGIN = "operator"

  # A node's PR in the demo repo, numbered after its issues, a base unless told.
  #
  # @param number [Integer] the PR's own
  # @param title [String]
  # @param mergeable [Dev::Plan::PullRequest::Mergeability]
  # @param checks [Dev::Plan::PullRequest::Checks]
  # @param labels [Array<String>]
  # @param patch_comment [String, nil]
  # @return [Dev::Plan::PullRequest]
  def demo_pull_request(number, title:, mergeable: Dev::Plan::PullRequest::Mergeability::Mergeable,
    checks: Dev::Plan::PullRequest::Checks::Success, labels: [], patch_comment: nil)
    PlanPullRequests.pull_request(
      url: "https://github.com/#{DEMO}/pull/#{number}", head: "ai/#{number}-x", title: title,
      mergeable: mergeable, checks: checks, labels: labels, patch_comment: patch_comment,
    )
  end

  # The board's plan: plans#1 over demo#10 (built on PR 110, blocked by
  # demo#30) and the sub-plan plans#2 over demo#21 (built on PR 121) and
  # demo#22; plans#3 over demo#30 (built on PR 130), the blocker outside.
  #
  # @return [FakePlanStore]
  def board_plan
    FakePlanStore.new
      .add("plans#1", title: "The plan", assignees: [DRIVER_LOGIN])
      .add("demo#10", title: "Base", parent: "plans#1", blocked_by: ["demo#30"], pull_request: demo_pull_request(110, title: "Base: the PR"))
      .add("plans#2", title: "Sub-plan", parent: "plans#1")
      .add("demo#21", title: "First of sub", parent: "plans#2", pull_request: demo_pull_request(121, title: "First: the PR"))
      .add("demo#22", title: "Second of sub", parent: "plans#2")
      .add("plans#3", title: "Other plan", assignees: [DRIVER_LOGIN])
      .add("demo#30", title: "Prereq elsewhere", parent: "plans#3", pull_request: demo_pull_request(130, title: "Prereq: the PR"))
  end

  # A plan of one leaf, demo#10 "Base", in the marks given.
  #
  # @param labels [Array<String>] the leaf's labels
  # @param blocked_by [Array<String>] refs the leaf waits on
  # @param pull_request [Dev::Plan::PullRequest, nil]
  # @param plan_labels [Array<String>] the plan's own labels — its root's row shows them (dev#1282)
  # @param assignees [Array<String>] the plan's assignees — the driver by default; none for a plan nobody drives (dev#1296)
  # @return [FakePlanStore]
  def leaf_plan(labels: [], blocked_by: [], pull_request: nil, plan_labels: [], assignees: [DRIVER_LOGIN])
    FakePlanStore.new
      .add("plans#1", title: "The plan", labels: plan_labels, assignees: assignees)
      .add("demo#10", title: "Base", parent: "plans#1", labels: labels, blocked_by: blocked_by, pull_request: pull_request)
  end

  # The plan's reach written as its pulled files under the checkout, as
  # the driver's pass leaves them: each node's file under
  # `<checkout>/.cursor/plans/`, the sync guard's bases beside the tree.
  #
  # @param checkout [Pathname, String] the driver's checkout
  # @param store [FakePlanStore] the plan as GitHub holds it
  # @param root [String] the ref the build stands on
  # @return [Array<Pathname>] the files written
  def pull_files(checkout, store, root: "plans#1")
    checkout = Pathname(checkout)
    reach = Dev::Plan::GraphReader.new(store: store).reach(Dev::Plan::IssueRef.parse(root, default_repo: "d3mlabs/plans"))
    mirror = Dev::Plan::ReachMirror.new(
      workspace: Dev::Plan::Workspace.new(project_root: checkout),
      merge_base: Dev::Plan::MergeBase.new(state_dir: (checkout / "merge-base").to_s),
    )
    mirror.refresh(reach)
  end
end
