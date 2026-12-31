# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"

transform!(RSpock::AST::Transformation)
class Dev::Plan::BodyTest < Minitest::Test
  REPO = "d3mlabs/plans"

  TEMPLATED = <<~MARKDOWN
    # Graph verb

    Target repos: d3mlabs/dev, d3mlabs/ai-flow <!-- where children route -->

    ## Problem / Opportunity

    Nothing reads the DAG.

    ## Success criteria

    - `dev plan graph 106` lists the sub-plans

    ### Scope

    #### In

    The verb and its flags.

    #### Out

    The driver.

    #### Provides

    - `graph verb` — the DAG read off GitHub
    - Plain contract — no code span
    - ai-flow delegation — `/build` → `dev plan build`

    #### Consumes

    - `scope template` — dev#1071
    - `executor port` — https://github.com/d3mlabs/dev/issues/1077
    - unnamed thing — plans#53

    ### Amends

    - plans#104 § *states* — added `busy` (done 2026-12-18)
    - plans#104 § *reach* — split from subtree

    ### Rollout

    1. Merge. 2. A human *(human)* flips the label.

    ## Subtasks
    <!-- dev-plan:subtasks staged -->
    - one: One — repo d3mlabs/dev
  MARKDOWN

  def parse(text)
    Dev::Plan::Body.parse(text, owner_repo: REPO)
  end

  test "a body with the four Scope subsections is templated and its sections read by heading" do
    Given
    body = parse(TEMPLATED)

    Expect
    body.templated?
    body.title == "Graph verb"
    body.goal == "Nothing reads the DAG."
    body.success_criteria == "- `dev plan graph 106` lists the sub-plans"
    body.in_text == "The verb and its flags."
    body.out_text == "The driver."
    body.rollout == "1. Merge. 2. A human *(human)* flips the label."
    body.target_repos == ["d3mlabs/dev", "d3mlabs/ai-flow"]
    body.staged_subtasks?
    body.rollout_names_human_step?
  end

  test "a Provides entry is named by its leading code span; one written without it, or with the code span mid-text, has no name" do
    Expect
    parse(TEMPLATED).provides == [
      Dev::Plan::Body::Contract.new(name: "graph verb", text: "`graph verb` — the DAG read off GitHub"),
      Dev::Plan::Body::Contract.new(name: nil, text: "Plain contract — no code span"),
      Dev::Plan::Body::Contract.new(name: nil, text: "ai-flow delegation — `/build` → `dev plan build`"),
    ]
  end

  test "Consumes entries carry their name and the refs they name, short forms read against the body's repo" do
    Given
    consumes = parse(TEMPLATED).consumes

    Expect
    consumes.map(&:name) == ["scope template", "executor port", nil]
    consumes.map { |entry| entry.refs.map(&:to_s) } == [["d3mlabs/dev#1071"], ["d3mlabs/dev#1077"], ["d3mlabs/plans#53"]]
    consumes.first == Dev::Plan::Body::Consumption.new(
      name: "scope template", refs: [Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/dev", number: 1071)], text: "`scope template` — dev#1071",
    )
  end

  test "Amends entries know whether they carry the done mark" do
    Expect
    parse(TEMPLATED).amends.map(&:done?) == [true, false]
    parse(TEMPLATED).amends.last == Dev::Plan::Body::Amendment.new(text: "plans#104 § *reach* — split from subtree")
  end

  test "a body without the Scope subsections is opaque, and every section reads empty" do
    Given
    body = parse("# A bug\n\nIt crashes.\n")

    Expect
    !body.templated?
    body.title == "A bug"
    body.goal == ""
    body.provides == []
    body.consumes == []
    body.amends == []
    body.target_repos == []
    !body.staged_subtasks?
    !body.rollout_names_human_step?
  end

  test "with_target_repos rewrites the line as the repos given, dropping its comment; a body without the line is unchanged" do
    Given
    grown = parse(TEMPLATED).with_target_repos(["d3mlabs/dev", "d3mlabs/ai-flow", "d3mlabs/fleet"])

    Expect
    grown.target_repos == ["d3mlabs/dev", "d3mlabs/ai-flow", "d3mlabs/fleet"]
    grown.text.include?("# Graph verb\n\nTarget repos: d3mlabs/dev, d3mlabs/ai-flow, d3mlabs/fleet\n\n## Problem / Opportunity")
    grown.in_text == parse(TEMPLATED).in_text
    parse("# T\n\nBody.\n").with_target_repos(["d3mlabs/dev"]).text == "# T\n\nBody.\n"
  end

  test "headings inside fenced code are not sections" do
    Given
    body = parse("# T\n\n```md\n#### In\n#### Out\n#### Provides\n#### Consumes\n```\n")

    Expect
    !body.templated?
  end

  test "a Subtasks section #{label} reads as state #{state.inspect}, staged: #{staged}" do
    Given
    body = parse("# T\n\n## Subtasks\n#{section}\n## Team\n")

    Expect
    body.subtasks_state == state
    body.staged_subtasks? == staged
    body.subtasks_lines.join("\n").strip == section.strip

    Where
    label                        | section                                                          | state     | staged
    "with the staged marker"     | "<!-- dev-plan:subtasks staged -->\n- a: A — repo d3mlabs/dev\n" | "staged"  | true
    "with the applied marker"    | "<!-- dev-plan:subtasks applied -->\n- a: d3mlabs/dev#2 — A\n"   | "applied" | false
    "with a fenced yaml block"   | "\n```yaml\n- a\n```\n"                                          | nil       | false
    "already applied, no marker" | "\n- [x] one\n"                                                  | nil       | false
  end

  test "names_command_or_end_state? is #{expected} for #{label}" do
    Expect
    parse(text).names_command_or_end_state? == expected

    Where
    label                               | text                                                | expected
    "a command in the body"             | "# Flip the label\n\nRun `gh label add held`.\n"    | true
    "success criteria"                  | "# Flip\n\n## Success criteria\n\n- label is on\n"  | true
    "a done-when sentence"              | "# Flip\n\nDone when the label is on.\n"            | true
    "a code span in the title alone"    | "# Flip `held`\n\nSomeone does it.\n"               | false
    "prose naming nothing"              | "# Flip\n\nSomeone does it.\n"                      | false
  end

  test "reads_as_plan_edit? is #{expected} for #{label}" do
    Expect
    parse(text).reads_as_plan_edit? == expected

    Where
    label                                  | text                                                            | expected
    "a title amending a plan by ref"       | "# Amend plans#104 with the busy state\n"                       | true
    "an In rewriting a plan by URL"        | "# T\n\n#### In\n\nRewrite https://github.com/d3mlabs/plans/issues/104 § states.\n" | true
    "an amend verb with no ref"            | "# Amend the README\n"                                          | false
    "a ref with no editing verb"           | "# Build plans#104's graph verb\n"                              | false
  end

  test "model is #{expected.inspect} for #{label}" do
    Expect
    parse(text).model == expected

    Where
    label                           | text                                                       | expected
    "a Model: line"                 | "# T\n\nModel: acme-large-v2\n\nBody.\n"                   | "acme-large-v2"
    "a Model: line with a comment"  | "# T\n\nModel: acme-mini <!-- cheap is fine here -->\n"    | "acme-mini"
    "a blank Model: line"           | "# T\n\nModel:\n"                                          | nil
    "a comment alone"               | "# T\n\nModel: <!-- the provider's id -->\n"               | nil
    "no Model: line"                | "# T\n\nBody.\n"                                           | nil
  end

  test "champion is #{expected.inspect} for #{label}" do
    Expect
    parse(text).champion == expected

    Where
    label                         | text | expected
    "the template's Team line"    | "# T\n\n## Team\n\nChampion: @JPDuchesne\nContributors:\n" | "JPDuchesne"
    "a bulleted, bold line"       | "# T\n\n- **Champion**: jp-d\n" | "jp-d"
    "a blank line"                | "# T\n\n## Team\n\nChampion:\n" | nil
    "no line"                     | "# T\n\nBody.\n" | nil
  end

  test "heading_anchors are GitHub's slugs of every heading, in order" do
    Expect
    parse("# T\n\n## Tech design\n\n### TL;DR\n\nx\n\n### Key decisions\n\n#### Decision: a Provides entry is a contract\n").heading_anchors ==
      ["t", "tech-design", "tldr", "key-decisions", "decision-a-provides-entry-is-a-contract"]
  end

  test "tldr is the TL;DR section's prose, and key_decisions the section with every decision under it, headings kept" do
    Given
    body = parse(<<~MARKDOWN)
      # Plan

      ## Tech design

      ### TL;DR

      One paragraph of the whole.

      ### Key decisions

      The ones that bind.

      #### Decision: the store is a port

      **Recommendation: one Store.**

      Rejected: two.

      #### Decision: marks are GitHub's

      A PR or a closure.

      ### Rollout

      Not a decision.
    MARKDOWN

    Expect
    body.tldr == "One paragraph of the whole."
    body.key_decisions == <<~TEXT.strip
      The ones that bind.

      #### Decision: the store is a port

      **Recommendation: one Store.**

      Rejected: two.

      #### Decision: marks are GitHub's

      A PR or a closure.
    TEXT
  end

  test "tldr and key_decisions are empty when the sections are absent" do
    Expect
    parse("# T\n\nA bug.\n").tldr == ""
    parse("# T\n\nA bug.\n").key_decisions == ""
  end

  test "anchor of #{heading.inspect} is #{expected.inspect}, as GitHub slugs it" do
    Expect
    Dev::Plan::Body.anchor(heading) == expected

    Where
    heading                                  | expected
    "### TL;DR"                              | "tldr"
    "### Key decisions"                      | "key-decisions"
    "#### Decision: the store is a port"     | "decision-the-store-is-a-port"
    "## Problem / Opportunity"               | "problem--opportunity"
    "Success criteria"                       | "success-criteria"
    "#### `dev plan push` drift_report (v2)" | "dev-plan-push-drift_report-v2"
  end

  test "anchored_sections keys every section by its anchor, each with the subsections under it" do
    Given
    body = parse(<<~MARKDOWN)
      # Plan

      ## Tech design

      ### Key decisions

      The ones that bind.

      #### Decision: one store

      **Recommendation: one.**

      ### Rollout

      Merge.
    MARKDOWN

    When
    sections = body.anchored_sections

    Then
    sections.keys == ["tech-design", "key-decisions", "decision-one-store", "rollout"]
    sections.fetch("key-decisions") == "The ones that bind.\n\n#### Decision: one store\n\n**Recommendation: one.**"
    sections.fetch("decision-one-store") == "**Recommendation: one.**"
    sections.fetch("rollout") == "Merge."
  end

  test "anchors_linking lists the anchors the body links on the given issue, in order, each once" do
    Given
    parent = Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 106)
    body = parse(<<~MARKDOWN)
      # Node

      ## Background

      Parent: https://github.com/d3mlabs/plans/issues/106#tldr — the TL;DR,
      https://github.com/d3mlabs/plans/issues/106#key-decisions and
      https://github.com/d3mlabs/plans/issues/106#decision-one-store (again:
      https://github.com/d3mlabs/plans/issues/106#tldr).

      A sibling's anchor is not this parent's: https://github.com/d3mlabs/plans/issues/107#rollout.
      Nor is the issue itself: https://github.com/d3mlabs/plans/issues/106.
    MARKDOWN

    Expect
    body.anchors_linking(parent) == ["tldr", "key-decisions", "decision-one-store"]
    body.anchors_linking(Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 107)) == ["rollout"]
    parse("# T\n\nNo links.\n").anchors_linking(parent) == []
  end
end
