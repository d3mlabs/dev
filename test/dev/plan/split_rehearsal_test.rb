# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "json"
require "pathname"
require "support/fake_plan_store"

transform!(RSpock::AST::Transformation)
class Dev::Plan::SplitRehearsalTest < Minitest::Test
  REPO = "d3mlabs/demo"
  PLAN = Dev::Plan::IssueRef.new(owner_repo: REPO, number: 1)

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

  # The plan provides `thing` and `verb`; an issue outside it provides `flag`.
  def store(external: true)
    store = FakePlanStore.new
      .add("#{REPO}#1", title: "Plan", body: FakePlanStore.templated_body(title: "Plan", provides: ["`thing` — t", "`verb` — v"]))
    return store unless external

    store.add("d3mlabs/plans#104", title: "Elsewhere", body: FakePlanStore.templated_body(title: "Elsewhere", provides: ["`flag` — f"]))
  end

  EXTERNAL_NOTICE = "waits on d3mlabs/plans#104 outside d3mlabs/demo#1 — an external blocker"

  # Base provides `thing`; Dependent (manual) provides `verb`, consuming Base's `thing` and plans#104's `flag`.
  def proposal(dependent_provides: "verb")
    Dev::Plan::SplitProposal.parse(JSON.generate("nodes" => [
      { "title" => "Base", "goal" => "Why.", "success_criteria" => ["works"], "in" => "Base.", "out" => "Rest.",
        "provides" => [{ "name" => "thing", "text" => "the thing" }] },
      { "title" => "Dependent", "manual" => true, "goal" => "Why.", "success_criteria" => ["run `dev x`"], "in" => "Dep.", "out" => "Rest.",
        "provides" => [{ "name" => dependent_provides, "text" => "the verb" }],
        "consumes" => [{ "name" => "thing", "from" => 0 }, { "name" => "flag", "from" => "d3mlabs/plans#104" }] },
    ]), default_repo: REPO)
  end

  def stage_of(proposal, map: {})
    drafts = proposal.entries.to_h do |entry|
      draft = Dev::Plan::NodeDraft.compose(
        entry: entry, proposal: proposal, parent: PLAN, parent_title: "Plan", map: map, path: Pathname.new("/plans/split-gh-1-#{entry.slug}.plan.md"),
      )
      [entry.slug, draft]
    end
    entries = proposal.entries.map { |entry| drafts.fetch(entry.slug).entry(manual: entry.manual) }
    [Dev::Plan::SplitStage.new(state: "staged", mappings: [], entries: entries), drafts]
  end

  def rehearse(store, stage, drafts, champion: "jp")
    reader = Dev::Plan::GraphReader.new(store: store)
    Dev::Plan::SplitRehearsal.new(graph_reader: reader, store: store, clock: -> { Time.utc(2026, 12, 29, 12) })
      .call(plan: store.fetch(PLAN), stage: stage, drafts: drafts, champion: champion)
  end

  test "a staged plan that would pass the check fails nothing: the entries are nodes with their edges, marks and champion, the external consumed issue read as a leaf whose Provides match" do
    Given
    store = self.store
    stage, drafts = stage_of(proposal)

    When
    findings = rehearse(store, stage, drafts)

    Then "the one finding is the external edge's notice, named by slug"
    findings.map { |finding| [finding.failure, finding.text] } == [[false, "notice dependent: #{EXTERNAL_NOTICE}"]]
    store.leaf_fetched == [ref("plans#104")]
  end

  test "a finding names a staged node by its slug, never a provisional number" do
    Given "Dependent provides `other`, so the root's `verb` is unrealized and Dependent is a sink"
    stage, drafts = stage_of(proposal(dependent_provides: "other"))

    When
    findings = rehearse(store, stage, drafts)

    Then
    findings.select(&:failure).map(&:text).sort == [
      "failure d3mlabs/demo#1: Provides `verb` is realized by no child",
      "failure dependent: is a sink (no sibling waits on it) whose Provides realizes no root Provides entry",
    ]
    findings.none? { |finding| finding.text.include?(Dev::Plan::SplitRehearsal::PROVISIONAL_BASE.to_s) }
  end

  test "a manual entry under no champion is the check's notice, and an entry rewriting a node stands in for it" do
    Given "Dependent exists as #11 with an assignee and an edge of its own; the stage rewrites it"
    store = self.store
      .add("#{REPO}#11", title: "Dependent", parent: "#{REPO}#1", assignees: ["al"], labels: ["manual"],
        body: FakePlanStore.templated_body(title: "Dependent", provides: ["`verb` — old"]))
    proposal = self.proposal
    base_stage, drafts = stage_of(proposal)
    base, dependent = base_stage.entries
    rewrite = Dev::Plan::SplitStage::Entry.new(
      slug: dependent.slug, title: dependent.title, repo: dependent.repo, manual: dependent.manual, consumes: dependent.consumes,
      consumed_refs: dependent.consumed_refs, rewrites: ref("#11"), rewrites_at: "2026-12-19T09:00:00Z",
    )
    stage = Dev::Plan::SplitStage.new(state: "staged", mappings: [], entries: [base, rewrite])

    When
    findings = rehearse(store, stage, drafts, champion: nil)

    Then "no failure: #11 keeps its assignee, so the manual node has one; the findings name it by its ref, its body the draft's"
    findings.map { |finding| [finding.failure, finding.text] } == [[false, "notice d3mlabs/demo#11: #{EXTERNAL_NOTICE}"]]
  end

  test "a consumed issue the store cannot read is left out, and the check names it as the unreadable target" do
    Given
    store = self.store(external: false)
    stage, drafts = stage_of(proposal)

    When
    findings = rehearse(store, stage, drafts)

    Then
    store.leaf_fetched == [ref("plans#104")]
    failures = findings.select(&:failure).map(&:text)
    !failures.empty?
    failures.all? { |text| text.include?("d3mlabs/plans#104") }
  end
end
