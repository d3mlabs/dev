# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "json"
require "pathname"
require "tmpdir"
require "support/fake_plan_store"

transform!(RSpock::AST::Transformation)
class Dev::Plan::NodeDraftTest < Minitest::Test
  REPO = "d3mlabs/demo"
  PLAN = Dev::Plan::IssueRef.new(owner_repo: REPO, number: 1)
  PATH = Pathname.new("/plans/split-gh-1-x.plan.md")

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: REPO)
  end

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

  def compose(index, map: {})
    Dev::Plan::NodeDraft.compose(
      entry: proposal.entries.fetch(index), proposal: proposal, parent: PLAN, parent_title: "Plan", map: map, path: PATH,
    )
  end

  test "compose renders a templated draft: the draft header, a Model line, the parent's anchors as Background, sibling tokens, external refs" do
    When
    draft = compose(1)

    Then "the header names the slug and the plan; the body is the template's, the section's facts absent from it"
    draft.slug == "dependent"
    draft.path == PATH
    draft.title == "Dependent"
    draft.repo == "d3mlabs/other"
    draft.model == "acme-mini"
    draft.content.render.start_with?("<!-- ai-flow\nslug: dependent\nplan: d3mlabs/demo#1\n-->\n# Dependent\n\nModel: acme-mini\n\n## Problem / Opportunity\n\nWhy two.\n")
    !draft.body.include?("Repo:")
    !draft.body.include?("Manual:")
    draft.body.include?("## Success criteria\n\n- run `dev x`\n- it shows\n")
    draft.body.include?("### Background\n\nPart of [d3mlabs/demo#1](https://github.com/d3mlabs/demo/issues/1), *Plan*.")
    draft.body.include?("#### Out\n\nNothing else.\n- d3mlabs/demo#base — Base\n")
    draft.body.include?("#### Provides\n\n- `verb` — the verb\n")
    draft.body.include?("#### Consumes\n\n- `thing` — d3mlabs/demo#base\n- `flag` — plans#104\n")
    draft.body.end_with?(
      "### Design\n\nA line; see [the decision](https://github.com/d3mlabs/demo/issues/1#decision-one) " \
      "and [Rollout](https://github.com/d3mlabs/demo/issues/1#rollout).\n",
    )
    Dev::Plan::Body.parse(draft.body, owner_repo: draft.repo).templated?
    draft.sibling_slugs == ["base"]
    draft.consumed_slugs == ["base"]
    draft.consumed_refs == [ref("plans#104")]
  end

  test "compose writes a sibling the map knows by its ref, relative to the draft's repo" do
    When
    draft = compose(1, map: { "base" => ref("#10") })

    Then
    draft.body.include?("- `thing` — demo#10\n")
    draft.body.include?("- demo#10 — Base\n")
    draft.sibling_slugs == []
  end

  test "a draft with no Consumes writes Nothing, and no Out siblings when none are near" do
    When
    draft = compose(0)

    Then
    draft.body.include?("#### Consumes\n\nNothing\n")
    draft.body.include?("#### Out\n\nThe rest.\n\n#### Provides")
    draft.model.nil?
  end

  test "keep renders a kept node's own body under the draft header, the missing Consumes entries #{placed}" do
    Given "Late as an existing node whose body lacks the proposal's `verb` Consumes; Dependent not yet created"
    body = FakePlanStore.templated_body(title: "Late", provides: ["`late` — the author's"], extra: "The author's paragraph.")
    body = body.sub("#### Consumes\n\n\n\n", "#### Consumes\n\n#{section}\n\n") unless section.empty?
    existing = FakePlanStore.new.add("#{REPO}#12", title: "Late", body: body).fetch(ref("#12")).root
    entry = proposal.entries.fetch(2)

    When
    draft = Dev::Plan::NodeDraft.keep(entry: entry, proposal: proposal, node: existing, consumes: entry.consumes, parent: PLAN, map: {}, path: PATH)

    Then
    draft.slug == "late"
    draft.content.render.start_with?("<!-- ai-flow\nslug: late\nplan: d3mlabs/demo#1\n-->\n# Late\n\n## Problem / Opportunity\n")
    draft.body.include?("- `late` — the author's\n")
    draft.body.include?("#### Consumes\n\n#{expected}\n\nThe author's paragraph.\n")
    draft.consumed_slugs == ["dependent"]

    Where
    placed                          | section                  | expected
    "in place of an empty section"  | ""                       | "- `verb` — d3mlabs/other#dependent"
    "in place of Nothing"           | "Nothing"                | "- `verb` — d3mlabs/other#dependent"
    "after the entries it has"      | "- `flag` — plans#104"   | "- `flag` — plans#104\n- `verb` — d3mlabs/other#dependent"
  end

  test "entry is the draft as a section line: title and Consumes from the body, the other facts as given" do
    Given
    draft = compose(1)

    When
    entry = draft.entry(manual: true, rewrites: ref("#11"), rewrites_at: "2026-12-20T10:00:00Z")

    Then
    entry.render == "dependent: Dependent — repo d3mlabs/other — manual — consumes base, plans#104 — rewrites d3mlabs/demo#11 @ 2026-12-20T10:00:00Z"
    compose(0).entry(manual: false).render == "base: Base — repo d3mlabs/demo"
  end

  test "issue_body resolves the tokens; blocked_by is the Consumes siblings and refs" do
    Given
    draft = compose(1)
    refs = { "base" => ref("#10") }

    When
    body = draft.issue_body(refs)

    Then
    body.start_with?("# Dependent\n\nModel: acme-mini\n\n## Problem / Opportunity\n")
    body.include?("- `thing` — demo#10\n- `flag` — plans#104\n")
    body.include?("- demo#10 — Base\n")
    draft.blocked_by(refs) == [ref("#10"), ref("plans#104")]
    draft.resolvable?(refs)
    !draft.resolvable?({})
  end

  test "an unresolved token is left as written under pending" do
    Expect
    compose(1).issue_body({}, pending: true).include?("- `thing` — d3mlabs/demo#base\n")
  end

  test "an unresolved token is refused" do
    When
    compose(1).issue_body({})

    Then
    e = raises Dev::Plan::NodeDraft::UnresolvedSiblingError
    e.message == "dependent names base, which the stage has no issue for"
  end

  test "blocked_by refuses a Consumes sibling with no ref" do
    When
    compose(1).blocked_by({})

    Then
    e = raises Dev::Plan::NodeDraft::UnresolvedSiblingError
    e.message == "dependent waits on base, which the stage has no issue for"
  end

  test "a token is a slug in a repo, never a ref, a URL anchor or a word's tail" do
    Expect
    text.scan(Dev::Plan::NodeDraft::SIBLING_TOKEN).map(&:last) == slugs

    Where
    text                                                       | slugs
    "- `x` — d3mlabs/demo#base"                                | ["base"]
    "see d3mlabs/demo#12 and demo#13"                          | []
    "https://github.com/d3mlabs/demo/issues/1#decision-one"    | []
    "acme/tool#v2-reader, or tool#v2"                          | ["v2-reader"]
  end

  test "read takes a draft off its file, and refuses #{label}" do
    Given
    dir = Pathname.new(Dir.mktmpdir("node-draft-"))
    path = dir / "split-gh-1-x.plan.md"
    path.write(text)

    When
    Dev::Plan::NodeDraft.read(path, repo: REPO)

    Then
    e = raises Dev::Plan::NodeDraft::MalformedError
    e.message == "#{path} #{fragment}"

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    label                           | text                                                       | fragment
    "a file without a draft header" | "# T\n\nbody\n"                                            | "carries no draft header (`slug:` and `plan:`)"
    "a draft without a title"       | "<!-- ai-flow\nslug: x\nplan: d3mlabs/demo#1\n-->\nbody\n" | "opens with no `# <title>` line"
  end

  test "a draft edited by hand round-trips: read gives the header back and the body as the editor left it" do
    Given
    dir = Pathname.new(Dir.mktmpdir("node-draft-"))
    path = dir / "split-gh-1-edited.plan.md"
    text = "<!-- ai-flow\nslug: edited\nplan: d3mlabs/demo#1\n-->\n# Edited\n\n## Problem / Opportunity\n\nWhy.\n\n#### Consumes\n\n- `x` — d3mlabs/demo#base\n"
    path.write(text)

    When
    draft = Dev::Plan::NodeDraft.read(path, repo: REPO)

    Then
    [draft.slug, draft.header.plan, draft.title, draft.path] == ["edited", PLAN, "Edited", path]
    draft.content.render == text
    draft.entry(manual: false).render == "edited: Edited — repo d3mlabs/demo — consumes base"

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
