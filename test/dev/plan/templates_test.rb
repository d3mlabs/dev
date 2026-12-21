# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "pathname"

transform!(RSpock::AST::Transformation)
class Dev::Plan::TemplatesTest < Minitest::Test
  test "render_mirror wraps the bundle body in GitHub front matter and the dev marker" do
    When "rendering the mirror"
    rendered = Dev::Plan::Templates.render_mirror

    Then "front matter leads, the marker follows, and the bundle body — both halves — is verbatim"
    rendered.start_with?("---\nname: Tech design\n")
    rendered.include?(Dev::Plan::Templates::MARKER)
    rendered.end_with?(Dev::Plan::Templates.bundle_body)
    Dev::Plan::Templates.bundle_body.include?("## Problem / Opportunity")
    Dev::Plan::Templates.bundle_body.include?("## Tech design")
  end

  test "bundle body's Tech design skeleton carries Scope, the optional Amends and a Rollout section between Key decisions " \
       "and Other considerations" do
    Given "the H3 headings of the bundle body, in document order"
    headings = Dev::Plan::Templates.bundle_body.scan(/^### (.+)$/).flatten

    Expect "Amends — the edits this plan made to other plans — follows Scope; Rollout sits right before the catch-all"
    headings == ["TL;DR", "Background", "Scope", "Amends", "Key decisions", "Rollout", "Other considerations", "Appendix"]
  end

  test "Scope carries the four fixed subsections graph --check and build-node read by name, in order, and nothing else at H4" do
    Given "the Scope section of the bundle body"
    scope = Dev::Plan::Templates.bundle_body[/^### Scope\n.*?(?=^### )/m]

    Expect "In, Out, Provides, Consumes — the headings the Templates constants spell"
    scope.scan(/^#### .+$/) == Dev::Plan::Templates::SCOPE_SUBSECTIONS
    Dev::Plan::Templates::SCOPE_SUBSECTIONS == ["#### In", "#### Out", "#### Provides", "#### Consumes"]
    Dev::Plan::Templates.missing_scope_subsections(Dev::Plan::Templates.bundle_body) == []
  end

  test "Provides guidance says what an entry is — something pinned, called, run or read at a release — and that a " \
       "document's state never is one; Consumes guidance ties each entry to a blocked_by edge" do
    Given "the Provides and Consumes subsections"
    body = Dev::Plan::Templates.bundle_body
    provides = body[/^#### Provides\n.*?(?=^#### )/m].gsub(/\s+/, " ")
    consumes = body[/^#### Consumes\n.*?(?=^### )/m].gsub(/\s+/, " ")

    Expect
    provides.include?("pins, calls, runs or reads at a release")
    provides.include?("The state of another document is never one")
    consumes.include?("`blocked_by` edge")
  end

  test "Amends guidance carries the entry shape and says the edit is made through dev plan, never as a node" do
    Given "the Amends section"
    amends = Dev::Plan::Templates.bundle_body[/^### Amends\n.*?(?=^### )/m]

    Expect
    amends.include?("`<plan> § <anchor> — <what changed> (done <date>)`")
    amends.include?("never as a node")
    amends.include?("`dev plan`")
  end

  test "Rollout section's author guidance states the two principles, then the staged-migration shape, in that order" do
    Given "the Rollout section of the bundle body"
    rollout = Dev::Plan::Templates.bundle_body[/^### Rollout\n.*?(?=^### )/m]

    When "reading the guidance's bold leads in document order"
    principles = rollout.scan(/^\d+\. \*\*(.+?)\*\*/).flatten

    Then "release order, then human steps as subtasks, then the usual shape — whose two human gates are steps of their own"
    principles == ["Order is a release question, not a merge question.", "A human step is a step.", "The usual shape"]
    rollout.scan(/^\s+\d+\. .*\*\(human\)\*/).size == 2
  end

  test "Rollout's cleanup step deletes a deprecated alias and records it under Removed; a by-name refusal is for a retired " \
       "value alone, with dev#778's app as the example" do
    Given "the cleanup step of the usual shape"
    rollout = Dev::Plan::Templates.bundle_body[/^### Rollout\n.*?(?=^### )/m]
    cleanup = rollout[/^\s+5\. the cleanup.*?(?=^\s+Example:)/m].gsub(/\s+/, " ")

    Expect "the changelog record replaces the load-time refusal; the example of a legitimate value stays"
    cleanup.include?("`### Removed`")
    cleanup.include?("`CHANGELOG.md`")
    cleanup.include?("no by-name refusal is written for a key")
    cleanup.include?("retired *value*")
    !rollout.include?("RetiredBuildLockError")
    rollout.include?("`group: app` → `project`")
  end

  test "Rollout's fixed items include Retired spellings and Release, each with a none for a plan that has nothing to write" do
    Given "the bulleted items a Rollout answers"
    rollout = Dev::Plan::Templates.bundle_body[/^### Rollout\n.*?(?=^### )/m]
    items = rollout.scan(/^- (.+?):/).flatten

    Expect
    items.include?("Retired spellings")
    items.include?("Release")
    rollout.include?("A plan that retires nothing writes \"none\"")
    rollout.include?("`## [Unreleased]` entries")
  end

  test "missing_scope_subsections names the headings a template lacks, in template order" do
    Given "a template carrying only two of the four, and one carrying none"
    partial = "### Scope\n\n#### Provides\n\n- `x`\n\n#### In\n\nSomething.\n"
    none = "### Scope\n\nWhat this design must accomplish.\n"

    Expect
    Dev::Plan::Templates.missing_scope_subsections(partial) == ["#### Out", "#### Consumes"]
    Dev::Plan::Templates.missing_scope_subsections(none) == Dev::Plan::Templates::SCOPE_SUBSECTIONS
    Dev::Plan::Templates.missing_scope_subsections(Dev::Plan::Templates.render_mirror) == []
  end

  test "body_of round-trips a rendered mirror back to the bundle body" do
    Expect
    Dev::Plan::Templates.body_of(Dev::Plan::Templates.render_mirror) == Dev::Plan::Templates.bundle_body
  end

  test "body_of strips custom front matter from a repo-owned template" do
    Given "a repo-owned template with its own front matter and no marker"
    content = "---\nname: Custom plan\nabout: Repo flavor.\n---\n\n## Custom section\n\nGuidance.\n"

    Expect
    Dev::Plan::Templates.body_of(content) == "## Custom section\n\nGuidance.\n"
  end

  test "body_of returns front-matter-less content unchanged" do
    Expect
    Dev::Plan::Templates.body_of("## Bare section\n") == "## Bare section\n"
  end

  test "mirrored? detects the dev marker" do
    Expect
    Dev::Plan::Templates.mirrored?(Dev::Plan::Templates.render_mirror) == true
    Dev::Plan::Templates.mirrored?("---\nname: Custom plan\n---\n\n## Custom section\n") == false
  end

  test "stale? flags a marker-carrying mirror that drifted from the bundle" do
    Given "an outdated mirror still carrying the marker"
    outdated = "---\nname: Tech design\n---\n#{Dev::Plan::Templates::MARKER}\n\n## Old section\n"

    Expect "only the drifted mirror is stale — current mirrors and repo-owned templates are not"
    Dev::Plan::Templates.stale?(outdated) == true
    Dev::Plan::Templates.stale?(Dev::Plan::Templates.render_mirror) == false
    Dev::Plan::Templates.stale?("## Repo-owned, no marker\n") == false
  end

  test "mirror_path is the conventional GitHub issue-template location" do
    Expect
    Dev::Plan::Templates.mirror_path("/repo") == Pathname("/repo/.github/ISSUE_TEMPLATE/plan.md")
  end
end
