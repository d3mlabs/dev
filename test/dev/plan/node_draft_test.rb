# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "json"
require "support/fake_plan_store"

transform!(RSpock::AST::Transformation)
class Dev::Plan::NodeDraftTest < Minitest::Test
  REPO = "d3mlabs/demo"
  PLAN = Dev::Plan::IssueRef.new(owner_repo: REPO, number: 1)

  # Three nodes: Base; Dependent on Base (manual, a model, near Base, an
  # external Consumes); Late, consuming Dependent.
  def proposal
    Dev::Plan::SplitProposal.parse(JSON.generate("nodes" => [
      { "title" => "Base", "goal" => "Why.", "success_criteria" => ["it works"], "in" => "The base.", "out" => "The rest.",
        "provides" => [{ "name" => "thing", "text" => "the thing" }] },
      { "title" => "Dependent", "repo" => "d3mlabs/other", "manual" => true, "model" => "acme-mini", "goal" => "Why two.",
        "success_criteria" => ["run `dev x`", "it shows"], "in" => "The dependent.", "out" => "Nothing else.", "near" => [0],
        "provides" => [{ "name" => "verb", "text" => "the verb" }],
        "consumes" => [{ "name" => "thing", "from" => 0 }, { "name" => "flag", "from" => "d3mlabs/plans#104" }],
        "design" => "### Design\n\nA line; see [the decision](#decision-one) and [Rollout](#rollout)." },
      { "title" => "Late", "goal" => "Why three.", "success_criteria" => ["done"], "in" => "Late.", "out" => "Early.",
        "provides" => [{ "name" => "late" }.merge("text" => "the late")], "consumes" => [{ "name" => "verb", "from" => 1 }] },
    ]), default_repo: REPO)
  end

  test "compose renders a templated draft: fact lines, the parent's anchors as Background, sibling tokens, external refs" do
    When
    draft = Dev::Plan::NodeDraft.compose(proposal: proposal, index: 1, parent: PLAN, parent_title: "Plan")

    Then "the file is named by index and slug, the facts sit under the title, the body is the template's"
    draft.basename == "01-dependent.plan.md"
    draft.title == "Dependent"
    draft.repo == "d3mlabs/other"
    draft.manual?
    draft.model == "acme-mini"
    draft.node.nil?
    draft.text.start_with?("# Dependent\n\nRepo: d3mlabs/other\nManual: yes\nModel: acme-mini\n\n## Problem / Opportunity\n\nWhy two.\n")
    draft.text.include?("## Success criteria\n\n- run `dev x`\n- it shows\n")
    draft.text.include?("### Background\n\nPart of [d3mlabs/demo#1](https://github.com/d3mlabs/demo/issues/1), *Plan*.")
    draft.text.include?("#### Out\n\nNothing else.\n- [d3mlabs/demo#?](00-base.plan.md) — Base\n")
    draft.text.include?("#### Provides\n\n- `verb` — the verb\n")
    draft.text.include?("#### Consumes\n\n- `thing` — [d3mlabs/demo#?](00-base.plan.md)\n- `flag` — plans#104\n")
    draft.text.end_with?(
      "### Design\n\nA line; see [the decision](https://github.com/d3mlabs/demo/issues/1#decision-one) " \
      "and [Rollout](https://github.com/d3mlabs/demo/issues/1#rollout).\n",
    )
    Dev::Plan::Body.parse(draft.text, owner_repo: draft.repo).templated?
    draft.siblings == ["00-base.plan.md"]
    draft.consumed_siblings == ["00-base.plan.md"]
    draft.consumed_refs == [Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 104)]
  end

  test "compose writes a kept sibling by its ref, and a rewrite's `Node:` line with the instant it was read" do
    Given "Base kept as #10, Dependent an existing node to rewrite"
    kept = { 0 => Dev::Plan::IssueRef.new(owner_repo: REPO, number: 10) }
    existing = FakePlanStore.new.add("#{REPO}#11", title: "Dependent", updated_at: "2026-12-20T10:00:00Z").fetch(
      Dev::Plan::IssueRef.new(owner_repo: REPO, number: 11),
    ).root

    When
    draft = Dev::Plan::NodeDraft.compose(proposal: proposal, index: 1, parent: PLAN, parent_title: "Plan", node: existing, kept: kept)

    Then
    draft.text.include?("Node: d3mlabs/demo#11 @ 2026-12-20T10:00:00Z\n")
    draft.node == Dev::Plan::IssueRef.new(owner_repo: REPO, number: 11)
    draft.node_synced_at == "2026-12-20T10:00:00Z"
    draft.text.include?("- `thing` — demo#10\n")
    !draft.text.include?("- [d3mlabs/demo#?]")
    draft.siblings == []
  end

  test "keep renders a kept node's own body under its facts and `Kept: yes`, the missing Consumes entries #{placed}" do
    Given "Late as an existing node whose body lacks the proposal's `verb` Consumes; Dependent not yet created"
    body = FakePlanStore.templated_body(title: "Late", provides: ["`late` — the author's"], extra: "The author's paragraph.")
    body = body.sub("#### Consumes\n\n\n\n", "#### Consumes\n\n#{section}\n\n") unless section.empty?
    existing = FakePlanStore.new.add("#{REPO}#12", title: "Late", body: body, updated_at: "2026-12-20T10:00:00Z").fetch(
      Dev::Plan::IssueRef.new(owner_repo: REPO, number: 12),
    ).root
    missing = proposal.entries.fetch(2).consumes

    When
    draft = Dev::Plan::NodeDraft.keep(proposal: proposal, index: 2, node: existing, consumes: missing, kept: {})

    Then
    draft.basename == "02-late.plan.md"
    draft.kept?
    draft.node == Dev::Plan::IssueRef.new(owner_repo: REPO, number: 12)
    draft.node_synced_at == "2026-12-20T10:00:00Z"
    draft.text.start_with?("# Late\n\nRepo: d3mlabs/demo\nNode: d3mlabs/demo#12 @ 2026-12-20T10:00:00Z\nKept: yes\n\n## Problem / Opportunity\n")
    draft.text.include?("- `late` — the author's\n")
    draft.text.include?("#### Consumes\n\n#{expected}\n\nThe author's paragraph.\n")
    draft.consumed_siblings == ["01-dependent.plan.md"]
    draft.issue_body({}, pending: true).start_with?("# Late\n\n## Problem / Opportunity\n")

    Where
    placed                          | section                  | expected
    "in place of an empty section"  | ""                       | "- `verb` — [d3mlabs/other#?](01-dependent.plan.md)"
    "in place of Nothing"           | "Nothing"                | "- `verb` — [d3mlabs/other#?](01-dependent.plan.md)"
    "after the entries it has"      | "- `flag` — plans#104"   | "- `flag` — plans#104\n- `verb` — [d3mlabs/other#?](01-dependent.plan.md)"
  end

  test "a draft with no Consumes writes Nothing, and no Out siblings when none are near" do
    When
    draft = Dev::Plan::NodeDraft.compose(proposal: proposal, index: 0, parent: PLAN, parent_title: "Plan")

    Then
    draft.text.include?("#### Consumes\n\nNothing\n")
    draft.text.include?("#### Out\n\nThe rest.\n\n#### Provides")
    !draft.manual?
    draft.model.nil?
  end

  test "issue_body drops the fact lines and resolves the tokens; blocked_by is the Consumes siblings and refs" do
    Given
    draft = Dev::Plan::NodeDraft.compose(proposal: proposal, index: 1, parent: PLAN, parent_title: "Plan")
    refs = { "00-base.plan.md" => Dev::Plan::IssueRef.new(owner_repo: REPO, number: 10) }

    When
    body = draft.issue_body(refs)

    Then
    body.start_with?("# Dependent\n\nModel: acme-mini\n\n## Problem / Opportunity\n")
    !body.include?("Repo:")
    !body.include?("Manual:")
    body.include?("- `thing` — demo#10\n- `flag` — plans#104\n")
    body.include?("- demo#10 — Base\n")
    draft.blocked_by(refs) == [
      Dev::Plan::IssueRef.new(owner_repo: REPO, number: 10), Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 104),
    ]
    draft.resolvable?(refs)
    !draft.resolvable?({})
  end

  test "an unresolved token is left as written under pending" do
    Given
    draft = Dev::Plan::NodeDraft.compose(proposal: proposal, index: 1, parent: PLAN, parent_title: "Plan")

    Expect
    draft.issue_body({}, pending: true).include?("[d3mlabs/demo#?](00-base.plan.md)")
  end

  test "an unresolved token is refused" do
    When
    Dev::Plan::NodeDraft.compose(proposal: proposal, index: 1, parent: PLAN, parent_title: "Plan").issue_body({})

    Then
    raises Dev::Plan::NodeDraft::UnresolvedSiblingError
  end

  test "blocked_by refuses a Consumes sibling with no ref" do
    When
    Dev::Plan::NodeDraft.compose(proposal: proposal, index: 1, parent: PLAN, parent_title: "Plan").blocked_by({})

    Then
    e = raises Dev::Plan::NodeDraft::UnresolvedSiblingError
    e.message.include?("01-dependent.plan.md waits on 00-base.plan.md")
  end

  test "a file #{label} is not a draft" do
    When
    Dev::Plan::NodeDraft.new(basename: "x.plan.md", text: text)

    Then
    e = raises Dev::Plan::NodeDraft::MalformedError
    e.message.include?(fragment)

    Where
    label                    | text                                       | fragment
    "without a title"        | "Repo: d3mlabs/demo\n"                     | "opens with no `# <title>` line"
    "without a repo line"    | "# T\n\nbody\n"                            | "carries no `Repo: owner/repo` line"
    "with a malformed node"  | "# T\n\nRepo: d3mlabs/demo\nNode: nope @ x\n" | "is not an issue reference"
  end

  test "a draft edited by hand round-trips: the facts are read off the lines, wherever the editor left them" do
    Given
    text = "# Edited\n\nRepo: d3mlabs/demo\nNode: #7 @ 2026-12-20T10:00:00Z\nManual: yes\n\n## Problem / Opportunity\n\nWhy.\n"

    When
    draft = Dev::Plan::NodeDraft.new(basename: "00-edited.plan.md", text: text)

    Then
    [draft.title, draft.repo, draft.node.to_s, draft.node_synced_at, draft.manual?] ==
      ["Edited", "d3mlabs/demo", "d3mlabs/demo#7", "2026-12-20T10:00:00Z", true]
    draft.issue_body({}) == "# Edited\n\n## Problem / Opportunity\n\nWhy.\n"
  end
end
