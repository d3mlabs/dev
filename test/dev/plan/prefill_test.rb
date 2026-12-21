# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::PrefillTest < Minitest::Test
  PARENT = Dev::Plan::Prefill::Parent.new(
    ref: Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 7),
    title: "Theme plan",
    html_url: "https://github.com/d3mlabs/demo/issues/7",
  )

  def sibling(number, title)
    Dev::Plan::SubIssues::Entry.new(ref: "d3mlabs/demo##{number}", title: title, state: "open", assignees: [], blocked_by: [])
  end

  def section(body, heading)
    body[/^#{Regexp.escape(heading)}\n.*?(?=^#|\z)/m]
  end

  test "a parent fills Background with its anchors and Out with its other children; blockers fill Consumes with a " \
       "placeholder each; every other section keeps its guidance" do
    Given "the bundle body, a parent with two children, and two blockers"
    body = Dev::Plan::Templates.bundle_body
    blockers = [
      Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 8),
      Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: 993),
    ]

    When "prefilling"
    filled = Dev::Plan::Prefill.apply(
      body, parent: PARENT, siblings: [sibling(8, "Sibling A"), sibling(9, "Sibling B")], blockers: blockers,
    )

    Then "the three sections hold the placement's facts, in the template's shapes; the sections around them are the " \
         "bundle's, untouched"
    section(filled, "### Background") == <<~MARKDOWN
      ### Background

      Part of [d3mlabs/demo#7](https://github.com/d3mlabs/demo/issues/7), *Theme plan*. Its [TL;DR](https://github.com/d3mlabs/demo/issues/7#tldr) and [Key decisions](https://github.com/d3mlabs/demo/issues/7#key-decisions) are this plan's background: link the anchors it relies on, never copy them.

    MARKDOWN
    section(filled, "#### Out") == "#### Out\n\n- d3mlabs/demo#8 — Sibling A\n- d3mlabs/demo#9 — Sibling B\n\n"
    section(filled, "#### Consumes") == "#### Consumes\n\n- `<name>` — d3mlabs/demo#8\n- `<name>` — d3mlabs/dev#993\n\n"
    section(filled, "### Scope") == section(body, "### Scope")
    section(filled, "#### In") == section(body, "#### In")
    section(filled, "#### Provides") == section(body, "#### Provides")
    section(filled, "### Amends") == section(body, "### Amends")
    filled.scan(/^#{Regexp.escape("#### Consumes")}$/).size == 1
  end

  test "a section the placement says nothing about keeps its guidance" do
    Given "the bundle body and blockers alone — no parent"
    body = Dev::Plan::Templates.bundle_body

    When "prefilling"
    filled = Dev::Plan::Prefill.apply(
      body, parent: nil, siblings: [], blockers: [Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 8)],
    )

    Then "Consumes is filled; Background and Out read as the bundle wrote them"
    section(filled, "#### Consumes") == "#### Consumes\n\n- `<name>` — d3mlabs/demo#8\n\n"
    section(filled, "### Background") == section(body, "### Background")
    section(filled, "#### Out") == section(body, "#### Out")
  end

  test "a parent with no other children fills Background and leaves Out's guidance" do
    Given "the bundle body and a parent whose only child is the plan being created"
    body = Dev::Plan::Templates.bundle_body

    When "prefilling"
    filled = Dev::Plan::Prefill.apply(body, parent: PARENT, siblings: [], blockers: [])

    Then
    section(filled, "### Background").include?("Part of [d3mlabs/demo#7]")
    section(filled, "#### Out") == section(body, "#### Out")
  end

  test "no placement leaves the body byte-identical" do
    Expect
    Dev::Plan::Prefill.apply(Dev::Plan::Templates.bundle_body, parent: nil, siblings: [], blockers: []) ==
      Dev::Plan::Templates.bundle_body
  end

  test "a template without the heading is left as it is — a repo-owned template need not carry the Scope subsections" do
    Given "a repo-owned template with a Background but no Scope subsections"
    body = "## Custom section\n\nRepo flavor.\n\n### Background\n\nOld guidance.\n\n### Scope\n\nFreeform.\n"

    When "prefilling with a parent and a blocker"
    filled = Dev::Plan::Prefill.apply(
      body, parent: PARENT, siblings: [sibling(8, "Sibling A")],
      blockers: [Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 8)],
    )

    Then "Background, the one heading it has, is filled; nothing else changes"
    section(filled, "### Background").include?("Part of [d3mlabs/demo#7]")
    filled.end_with?("### Scope\n\nFreeform.\n")
    !filled.include?("`<name>`")
  end

  test "a section that closes the document is filled to its end" do
    Given "a body whose last section is Consumes"
    body = "### Scope\n\n#### Consumes\n\nGuidance.\n"

    When "prefilling a blocker"
    filled = Dev::Plan::Prefill.apply(
      body, parent: nil, siblings: [], blockers: [Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/demo", number: 8)],
    )

    Then
    filled == "### Scope\n\n#### Consumes\n\n- `<name>` — d3mlabs/demo#8\n\n"
  end
end
