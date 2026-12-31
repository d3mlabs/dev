# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "json"

transform!(RSpock::AST::Transformation)
class Dev::Plan::SplitProposalTest < Minitest::Test
  REPO = "d3mlabs/demo"

  class << self
    # A well-formed node as the agent answers it; `overrides` replace fields.
    def node(overrides = {})
      {
        "title" => "Base", "repo" => REPO, "manual" => false, "goal" => "Why.", "success_criteria" => ["it works"],
        "in" => "The work.", "out" => "The rest.", "provides" => [{ "name" => "thing", "text" => "the thing" }],
      }.merge(overrides)
    end

    def json(nodes, amends: nil, target_repos: nil)
      data = { "nodes" => nodes }
      data["amends"] = amends if amends
      data["target_repos"] = target_repos if target_repos
      JSON.generate(data)
    end
  end

  test "parse reads the one JSON object out of the agent's prose, every field typed, refs against the plan's repo" do
    Given "two nodes, the second consuming the first and an issue of another repo, with prose around the object"
    output = <<~TEXT
      Here is the decomposition:
      #{self.class.json([
        self.class.node,
        self.class.node(
          "title" => "Dependent", "repo" => nil, "manual" => true, "model" => "acme-mini", "near" => [0],
          "consumes" => [{ "name" => "thing", "from" => 0 }, { "name" => "verb", "from" => "plans#104" }],
          "design" => "A line.",
        ),
      ], amends: [{ "plan" => "plans#104", "anchor" => "scope", "change" => "name the verb" }], target_repos: ["d3mlabs/demo", "d3mlabs/fleet"])}
      Done.
    TEXT

    When
    proposal = Dev::Plan::SplitProposal.parse(output, default_repo: REPO)

    Then "the entries carry the facts, defaults filled — the slug from the title when absent; the amendment names its plan"
    proposal.entries.map(&:title) == ["Base", "Dependent"]
    proposal.entries.map(&:slug) == ["base", "dependent"]
    base, dependent = proposal.entries
    [base.repo, base.manual, base.model, base.near, base.consumes, base.design] == [REPO, false, nil, [], [], nil]
    [dependent.repo, dependent.manual, dependent.model, dependent.near, dependent.design] == [REPO, true, "acme-mini", [0], "A line."]
    dependent.consumes.map(&:name) == ["thing", "verb"]
    dependent.consumes.map(&:from) == [0, Dev::Plan::IssueRef.new(owner_repo: "d3mlabs/plans", number: 104)]
    base.provides.map { |contract| [contract.name, contract.text] } == [["thing", "the thing"]]
    proposal.amends.map(&:to_s) == ["d3mlabs/plans#104 § scope — name the verb"]
    proposal.target_repos == ["d3mlabs/demo", "d3mlabs/fleet"]
  end

  test "a proposal without target_repos reaches no repo beyond its nodes'" do
    Expect
    Dev::Plan::SplitProposal.parse(self.class.json([self.class.node]), default_repo: REPO).target_repos == []
  end

  test "parse refuses #{label} with the malformed error naming it" do
    When
    Dev::Plan::SplitProposal.parse(output, default_repo: REPO)

    Then
    e = raises Dev::Plan::SplitProposal::MalformedError
    e.message.include?(fragment)

    Where
    label                                   | output                                                                         | fragment
    "no JSON object"                        | "I cannot."                                                                    | "no JSON object"
    "invalid JSON"                          | "{not json}"                                                                   | "not valid JSON"
    "an array"                              | "[1]"                                                                          | "no JSON object"
    "no nodes"                              | json([])                                                                       | "lists no nodes"
    "a node that is not an object"          | json([1])                                                                      | "node 0 is not an object"
    "an empty title"                        | json([node("title" => " ")])                                                   | "lacks a non-empty \"title\""
    "an overlong title"                     | json([node("title" => "x" * 257)])                                             | "longer than 256"
    "a repo not owner/repo"                 | json([node("repo" => "demo")])                                                 | "repo must be owner/repo"
    "an empty goal"                         | json([node("goal" => "")])                                                     | "lacks a non-empty \"goal\""
    "no success criteria"                   | json([node("success_criteria" => [])])                                         | "\"success_criteria\" list"
    "empty provides"                        | json([node("provides" => [])])                                                 | "\"provides\" list"
    "a provides entry not an object"        | json([node("provides" => ["x"])])                                              | "provides entry that is not"
    "a near index out of range"             | json([node("near" => [3])])                                                    | "not a node index (0 to 0)"
    "a node near itself"                    | json([node("near" => [0])])                                                    | "names the node itself"
    "a consumes entry not an object"        | json([node("consumes" => ["x"])])                                              | "consumes entry that is not"
    "a consumes from nothing"               | json([node("consumes" => [{ "name" => "x", "from" => nil }])])                 | "not a node index or an issue ref"
    "a consumes from a bad ref"             | json([node("consumes" => [{ "name" => "x", "from" => "nope" }])])              | "is not an issue reference"
    "a model that is not a string"          | json([node("model" => 3)])                                                     | "\"model\" must be a string"
    "out naming a sibling by index"         | json([node, node("title" => "Two", "out" => "The store (node 0); the rest.")]) | "node 1 (\"Two\")'s \"out\" names a sibling by its index (\"node 0\") — a sibling belongs in \"near\" or \"consumes\""
    "design naming siblings by index"       | json([node("design" => "Follows nodes 2–4.")])                                 | "\"design\" names a sibling by its index (\"nodes 2–4\")"
    "a criterion naming a sibling by index" | json([node("success_criteria" => ["kept until Node 6 drops it"])])             | "\"success_criteria\" names a sibling by its index (\"Node 6\")"
    "two nodes with one slug"               | json([node, node("title" => "Other", "slug" => "base")])                       | "share the slug \"base\" — slugs are the reconciliation key"
    "a slug that is not one"                | json([node("slug" => "Base Two")])                                             | "slug must be lowercase letters, digits and hyphens, not \"Base Two\""
    "amends not a list"                     | json([node], amends: { "plan" => "x" })                                        | "\"amends\" must be a list"
    "target_repos not a list"               | json([node], target_repos: "d3mlabs/fleet")                                    | "\"target_repos\" must be a list of owner/repo"
    "a target repo not owner/repo"          | json([node], target_repos: ["fleet"])                                          | "\"target_repos\" names \"fleet\", not owner/repo"
    "an amends entry without anchor"        | json([node], amends: [{ "plan" => "#1", "change" => "x" }])                    | "lacks a non-empty \"anchor\""
  end
end
