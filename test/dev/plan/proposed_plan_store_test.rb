# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "json"
require "support/fake_plan_store"

transform!(RSpock::AST::Transformation)
class Dev::Plan::ProposedPlanStoreTest < Minitest::Test
  REPO = "d3mlabs/demo"
  PLAN = Dev::Plan::IssueRef.new(owner_repo: REPO, number: 1)

  ROOT_BODY = <<~MARKDOWN
    # Plan

    ## Problem / Opportunity

    Why.

    ## Success criteria

    - it ships

    ## Team

    Champion: @jp

    ## Tech design

    ### TL;DR

    Two nodes.

    ### Scope

    #### In

    All of it.

    #### Out

    Nothing.

    #### Provides

    - `thing` — the thing
    - `verb` — the verb

    #### Consumes

    Nothing
  MARKDOWN

  def store_with(*extra)
    store = FakePlanStore.new.add("#{REPO}#1", title: "Plan", body: ROOT_BODY)
    extra.each { |args| store.add(*args.first, **args.last) }
    store
  end

  def proposal(second_title: "Dependent")
    Dev::Plan::SplitProposal.parse(JSON.generate("nodes" => [
      { "title" => "Base", "goal" => "Why.", "success_criteria" => ["works"], "in" => "Base.", "out" => "Rest.",
        "provides" => [{ "name" => "thing", "text" => "the thing" }] },
      { "title" => second_title, "manual" => true, "goal" => "Why.", "success_criteria" => ["run `dev x`"], "in" => "Dep.",
        "out" => "Rest.", "provides" => [{ "name" => "verb", "text" => "the verb" }], "consumes" => [{ "name" => "thing", "from" => 0 }] },
    ]), default_repo: REPO)
  end

  def drafts(proposal, node: nil, kept: {})
    proposal.entries.each_index.reject { |index| kept.key?(index) }.map do |index|
      Dev::Plan::NodeDraft.compose(
        proposal: proposal, index: index, parent: PLAN, parent_title: "Plan", node: (node if index == 1), kept: kept,
      )
    end
  end

  test "fetch of the plan lists the drafts as provisional nodes under it: bodies resolved, edges from Consumes, manual marks, the count" do
    Given
    store = store_with
    plan = store.fetch(PLAN)
    proposed = Dev::Plan::ProposedPlanStore.new(store: store, plan: plan, drafts: drafts(proposal), champion: "jp")

    When
    read = proposed.fetch(PLAN)

    Then "two provisional nodes, the second blocked by the first and marked manual with the champion; the root counts them"
    read.root.sub_issue_count == 2
    read.nodes.map(&:title) == ["Base", "Dependent"]
    base, dependent = read.nodes
    base.ref == Dev::Plan::IssueRef.new(owner_repo: REPO, number: Dev::Plan::ProposedPlanStore::PROVISIONAL_BASE)
    dependent.blocked_by == [base.ref]
    dependent.body.consumes.map(&:refs) == [[base.ref]]
    dependent.labels == ["manual"]
    dependent.assignees == ["jp"]
    base.labels == []
    read.nodes.all? { |node| node.parent == PLAN && node.open? && node.body.templated? }
    proposed.refs == { "00-base.plan.md" => base.ref, "01-dependent.plan.md" => dependent.ref }
  end

  test "a valid proposal passes graph --check through the proposed store; describe names a provisional ref by its draft" do
    Given
    store = store_with
    plan = store.fetch(PLAN)
    proposed = Dev::Plan::ProposedPlanStore.new(store: store, plan: plan, drafts: drafts(proposal), champion: "jp")

    When
    checks = Dev::Plan::Checks.new(reach: Dev::Plan::GraphReader.new(store: proposed).reach(PLAN)).call

    Then
    checks.none?(&:failure?)
    proposed.describe(Dev::Plan::Check.new(level: Dev::Plan::Check::Level::Failure, ref: proposed.refs.fetch("00-base.plan.md"), message: "m")) ==
      "failure 00-base.plan.md: m"
  end

  test "a proposal realizing no root entry fails the check, the failure on the real root" do
    Given "the second node renamed and providing nothing the root lists"
    store = store_with
    plan = store.fetch(PLAN)
    weak = Dev::Plan::SplitProposal.parse(JSON.generate("nodes" => [
      { "title" => "Base", "goal" => "Why.", "success_criteria" => ["works"], "in" => "Base.", "out" => "Rest.",
        "provides" => [{ "name" => "thing", "text" => "the thing" }] },
    ]), default_repo: REPO)
    proposed = Dev::Plan::ProposedPlanStore.new(store: store, plan: plan, drafts: drafts(weak), champion: "jp")

    When
    checks = Dev::Plan::Checks.new(reach: Dev::Plan::GraphReader.new(store: proposed).reach(PLAN)).call

    Then
    checks.select(&:failure?).map(&:to_s) == ["failure d3mlabs/demo#1: Provides `verb` is realized by no child"]
  end

  test "a draft rewriting an existing node takes its place with the node's marks; a kept node stays the store's; other refs pass through" do
    Given "Base exists and is kept; Dependent exists, labelled and assigned, and is rewritten"
    store = store_with(
      [["#{REPO}#10"], { title: "Base", parent: "#{REPO}#1", body: FakePlanStore.templated_body(title: "Base") }],
      [["#{REPO}#11"], { title: "Dependent", parent: "#{REPO}#1", labels: ["manual"], assignees: ["al"], author: "al",
                         body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — old"]) }],
      [["#{REPO}#2"], { title: "Other" }],
    )
    plan = store.fetch(PLAN)
    kept = { 0 => Dev::Plan::IssueRef.new(owner_repo: REPO, number: 10) }
    existing = plan.nodes.find { |node| node.ref.number == 11 }
    proposed = Dev::Plan::ProposedPlanStore.new(store: store, plan: plan, drafts: drafts(proposal, node: existing, kept: kept), champion: "jp")

    When
    read = proposed.fetch(PLAN)
    rewritten = proposed.fetch(Dev::Plan::IssueRef.new(owner_repo: REPO, number: 11))

    Then "two nodes, #10 as the store has it, #11 with the draft's body and edge over its own marks"
    read.root.sub_issue_count == 2
    read.nodes.map { |node| node.ref.number } == [10, 11]
    read.nodes.fetch(0).body.provides.map(&:name) == ["thing"]
    read.nodes.fetch(1).body.provides.map(&:text) == ["`verb` — the verb"]
    read.nodes.fetch(1).blocked_by == [Dev::Plan::IssueRef.new(owner_repo: REPO, number: 10)]
    [read.nodes.fetch(1).labels, read.nodes.fetch(1).assignees, read.nodes.fetch(1).author] == [["manual"], ["al"], "al"]
    rewritten.root.body.provides.map(&:text) == ["`verb` — the verb"]
    proposed.fetch(Dev::Plan::IssueRef.new(owner_repo: REPO, number: 2)).root.title == "Other"
    proposed.open_plans(REPO).map(&:number) == [1, 2]
  end

  test "a leaf read answers as a whole read does: the proposed root, a rewritten node, a provisional node, the store's for the rest (plans#136)" do
    Given "Dependent exists and is rewritten; another issue is the store's alone"
    store = store_with(
      [["#{REPO}#11"], { title: "Dependent", parent: "#{REPO}#1", body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — old"]) }],
      [["#{REPO}#2"], { title: "Other" }],
    )
    plan = store.fetch(PLAN)
    existing = plan.nodes.find { |node| node.ref.number == 11 }
    proposed = Dev::Plan::ProposedPlanStore.new(store: store, plan: plan, drafts: drafts(proposal, node: existing), champion: "jp")
    base_ref = proposed.refs.fetch("00-base.plan.md")

    When
    root = proposed.fetch_leaf(PLAN)
    rewritten = proposed.fetch_leaf(Dev::Plan::IssueRef.new(owner_repo: REPO, number: 11))
    provisional = proposed.fetch_leaf(base_ref)
    other = proposed.fetch_leaf(Dev::Plan::IssueRef.new(owner_repo: REPO, number: 2))

    Then "each the node its whole read would root; only the pass-through reached the store, as a leaf"
    [root.ref, root.sub_issue_count] == [PLAN, 2]
    [rewritten.ref.number, rewritten.body.provides.map(&:text), rewritten.blocked_by] == [11, ["`verb` — the verb"], [base_ref]]
    [provisional.ref, provisional.title, provisional.parent] == [base_ref, "Base", PLAN]
    other.title == "Other"
    store.leaf_fetched == [Dev::Plan::IssueRef.new(owner_repo: REPO, number: 2)]
  end
end
