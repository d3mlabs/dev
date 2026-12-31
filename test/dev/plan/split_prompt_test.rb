# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/fake_plan_store"
require "support/plan_pull_requests"

transform!(RSpock::AST::Transformation)
class Dev::Plan::SplitPromptTest < Minitest::Test
  REPO = "d3mlabs/demo"
  PLAN = Dev::Plan::IssueRef.new(owner_repo: REPO, number: 1)

  test "render carries the plan's body, each existing node with its state, the repo menu, the rules and the output shape" do
    Given "a plan with one closed node that has a PR"
    pull_request = PlanPullRequests.pull_request(url: "https://github.com/#{REPO}/pull/3", head: "ai/10-base", merged: true)
    store = FakePlanStore.new
      .add("#{REPO}#1", title: "Plan", body: "# Plan\n\nThe body.\n")
      .add("#{REPO}#10", title: "Base", parent: "#{REPO}#1", closure: Dev::Plan::Closure::Completed, pull_request: pull_request)

    When
    slugs = { Dev::Plan::IssueRef.new(owner_repo: REPO, number: 10) => "base" }
    text = Dev::Plan::SplitPrompt.new(plan: store.fetch(PLAN), repos: [REPO, "d3mlabs/other"], champion: "jp", slugs: slugs).render

    Then
    text.include?("PLAN d3mlabs/demo#1: Plan\n<<<BODY>>>\n# Plan\n\nThe body.\n<<<END BODY>>>")
    text.include?("EXISTING NODES — a re-run reconciles by slug: propose a node again under its slug to keep it")
    text.include?("NODE d3mlabs/demo#10: Base (closed, has a PR) — slug base")
    text.include?("a \"slug\" — a short lowercase name")
    text.include?("A title is at most #{Dev::Plan::SplitProposal::TITLE_LIMIT} characters")
    text.include?("\"near\" never lists the node itself")
    text.include?("{\"nodes\": [{\"slug\": \"short-name\", \"title\":")
    text.include?("REPOS — `Target repos:` lists d3mlabs/demo, d3mlabs/other; the first is the default.")
    text.include?("list every repo the nodes reach under \"target_repos\" and dev writes `Target repos:` from it")
    text.include?("\"change\" is one plain sentence")
    text.include?("\"target_repos\": [\"owner/repo\"]")
    text.include?("assigned to @jp, the plan's champion")
    text.include?("A node never edits a plan body.")
    text.include?("lists it under \"amends\"")
    text.include?("The `dev-plan` skill that applies to this proposal is #{Dev::Plan::Brief::SKILL_PATH}")
    text.include?("Link a section of the plan by its URL and anchor — https://github.com/d3mlabs/demo/issues/1#key-decisions — never a bare #anchor")
    text.include?("Prose never names a sibling by its index (\"node 3\")")
    text.include?(Dev::Plan::Provenance::FENCE_RULE)
    text.include?("OUTPUT — one JSON object, nothing else:")
    !text.include?("PREVIOUS PROPOSAL REFUSED")
  end

  test "a first split says so, a plan without a champion forbids manual nodes, and a repair round quotes the refusal" do
    Given
    store = FakePlanStore.new.add("#{REPO}#1", title: "Plan")

    When
    text = Dev::Plan::SplitPrompt.new(plan: store.fetch(PLAN), repos: [REPO], champion: nil, repair: "node 0 lacks a goal").render

    Then
    text.include?("EXISTING NODES — none: this is the plan's first split.")
    text.include?("the plan names no champion, so propose no manual node")
    text.end_with?("PREVIOUS PROPOSAL REFUSED — fix this and answer again:\nnode 0 lacks a goal\n")
  end
end
