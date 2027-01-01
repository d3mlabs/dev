# typed: false
# frozen_string_literal: true

require "test_helper"
require "dev/plan"
require "support/fake_plan_issues"
require "support/fake_plan_store"
require "support/plan_pull_requests"

# A GithubPullRequests stand-in serving a summary and a diff per PR URL,
# recording which were read.
class FakePullRequestReads
  attr_reader :read

  def initialize(details)
    @details = details
    @read = []
  end

  def fetch(url)
    @read << [:fetch, url]
    summary = @details.fetch(url).fetch(:summary)
    Dev::Plan::GithubPullRequests::Detail.new(number: 1, html_url: url, head: "ai/x", base: "main", title: "PR", body: summary, merged: false)
  end

  def diff(url)
    @read << [:diff, url]
    @details.fetch(url).fetch(:diff)
  end
end

# A Plan::Issues stand-in answering the provenance gate's permission
# lookups from the set of [login, repo] pairs that hold write.
class WriteHolders < FakePlanIssues
  def initialize(pairs)
    super()
    @pairs = pairs
  end

  def collaborator_permission(owner_repo, login)
    @pairs.include?([login, owner_repo]) ? "write" : "read"
  end
end

# Dev::Plan::Brief and its assembler: the prompt a node's pass hands the
# agent, assembled off the reach, the blockers' PRs and the provenance
# gate — the listed sections and nothing from comments.
transform!(RSpock::AST::Transformation)
class Dev::Plan::BriefTest < Minitest::Test
  PR_A = "https://github.com/d3mlabs/dev/pull/1"
  PR_B = "https://github.com/d3mlabs/dev/pull/2"

  PARENT_BODY = <<~MARKDOWN
    # The head

    ## Tech design

    ### TL;DR

    One paragraph.

    ### Key decisions

    #### Decision: one store

    **Recommendation: one.**

    ### Rollout

    Not background.
  MARKDOWN

  GRANDPARENT_BODY = <<~MARKDOWN
    # plans#104

    ### TL;DR

    The whole.

    ### Key decisions

    #### Decision: marks

    Durable.
  MARKDOWN

  def ref(text)
    Dev::Plan::IssueRef.parse(text, default_repo: "d3mlabs/dev")
  end

  def store
    FakePlanStore.new
      .add("plans#104", title: "plans#104", body: GRANDPARENT_BODY, author: "root-author")
      .add("dev#1105", title: "The head", body: PARENT_BODY, parent: "plans#104", author: "parent-author")
      .add(
        "dev#1071", title: "Template", parent: "dev#1105", author: "a",
        body: FakePlanStore.templated_body(title: "Template", provides: ["`plan template` — the Scope headings"]),
        pull_request: PlanPullRequests.pull_request(url: PR_A, head: "ai/1071-template"),
      )
      .add(
        "dev#1072", title: "Graph", parent: "dev#1105", author: "b", body: "# Graph\n\nA chore.\n",
        pull_request: PlanPullRequests.pull_request(url: PR_B, head: "ai/1072-graph", merged: true),
      )
      .add(
        "dev#1073", title: "Agent", parent: "dev#1105", author: "a", closure: Dev::Plan::Closure::NotPlanned,
        body: FakePlanStore.templated_body(title: "Agent", provides: ["`agent` — the launcher"]),
      )
      .add(
        "dev#1075", title: "Build node", parent: "dev#1105", blocked_by: %w[dev#1071 dev#1072 dev#1073],
        body: "# Build node\n\nModel: acme-mini\n\nThe node's own body.\n",
      )
      .add("dev#1076", title: "Stub", parent: "dev#1105")
  end

  def assemble(store, trusted:, bases: ["ai/1071-template"], rework: nil)
    reach = Dev::Plan::GraphReader.new(store: store).reach(ref("dev#1105"))
    reads = FakePullRequestReads.new(
      PR_A => { summary: "Adds the template.", diff: "diff --git a/t b/t\n+template\n" },
      PR_B => { summary: "Adds graph.", diff: "diff --git a/g b/g\n+graph\n" },
    )
    brief = Dev::Plan::BriefAssembler.new(store: store, pull_requests: reads, provenance: Dev::Plan::Provenance.new(issues: WriteHolders.new(trusted)))
      .assemble(reach, reach.node(ref("dev#1075")), bases: bases, rework: rework)
    [brief.render, reads]
  end

  # @return [Dev::Plan::Brief::Rework] the node's PR branch, rebased onto main
  def rework(conflicts: [], stopped: false, carried_workflows: [])
    Dev::Plan::Brief::Rework.new(
      pull_request_url: "https://github.com/d3mlabs/dev/pull/9", branch: "ai/1075-build-node", base: "main", conflicts: conflicts, stopped: stopped,
      carried_workflows: carried_workflows,
    )
  end

  EVERYONE = [["a", "d3mlabs/dev"], ["b", "d3mlabs/dev"], ["parent-author", "d3mlabs/dev"], ["root-author", "d3mlabs/plans"]].freeze

  test "the brief carries exactly the listed sections: the node's body, each blocker's Provides with its PR's summary and diff, the ancestors' TL;DR and Key decisions, the siblings' titles, the bases, the fence and the instructions" do
    When
    text, reads = assemble(store, trusted: EVERYONE)

    Then "the node's own body, verbatim"
    text.include?("NODE d3mlabs/dev#1075: Build node\n<<<BODY>>>\n# Build node\n\nModel: acme-mini\n\nThe node's own body.\n<<<END BODY>>>")

    # each blocker in edge order: Provides, PR summary and diff; an untemplated blocker says so; one closed without a PR says so
    text.index("<<<DEPENDENCY d3mlabs/dev#1071") < text.index("<<<DEPENDENCY d3mlabs/dev#1072")
    text.index("<<<DEPENDENCY d3mlabs/dev#1072") < text.index("<<<DEPENDENCY d3mlabs/dev#1073")
    text.include?("Provides:\n- `plan template` — the Scope headings\nPR: #{PR_A}\nSummary:\nAdds the template.\nDiff:\ndiff --git a/t b/t\n+template")
    text.include?("Provides:\n#{Dev::Plan::BriefAssembler::UNTEMPLATED_PROVIDES}\nPR: #{PR_B}")
    text.include?("<<<DEPENDENCY d3mlabs/dev#1073: Agent>>>\nProvides:\n- `agent` — the launcher\nPR: none (closed without one, or not yet on GitHub)")
    reads.read == [[:fetch, PR_A], [:diff, PR_A], [:fetch, PR_B], [:diff, PR_B]]

    # the parent first, then its parent, each its TL;DR and Key decisions with the decisions' headings, nothing else of the body
    text.index("<<<PLAN d3mlabs/dev#1105: The head>>>") < text.index("<<<PLAN d3mlabs/plans#104: plans#104>>>")
    text.include?("TL;DR:\nOne paragraph.\nKey decisions:\n#### Decision: one store\n\n**Recommendation: one.**\n<<<END PLAN>>>")
    text.include?("TL;DR:\nThe whole.\nKey decisions:\n#### Decision: marks\n\nDurable.\n<<<END PLAN>>>")
    !text.include?("Not background.")

    # the siblings' titles as out of scope, the node's own absent; the bases; the fence; the instructions
    text.include?("OUT OF SCOPE — sibling nodes of the same plan, each built by its own pass; implement only this node:\n- Template\n- Graph\n- Agent\n- Stub\n")
    !text.include?("- Build node\n")
    text.include?("BASES — the checkout stands on these refs, the dependencies' PR heads:\n- ai/1071-template")
    text.include?(Dev::Plan::Provenance::FENCE_RULE)
    text.include?("Do not create commits, branches, or PRs")
    text.include?("https://github.com/<owner>/<repo>/blob/HEAD/<path>")
  end

  test "the instructions name the running dev's own dev-plan skill as the one that applies, over any the session discovered, and keep file edits on the editor tool" do
    When
    text, = assemble(store, trusted: EVERYONE)

    Then "the skill is the one shipped with the dev that runs the pass — a checkout's under bin/dev, the installed tree's otherwise"
    text.include?("The `dev-plan` skill that applies to this pass is #{Dev::Skills::Layout::SHIPPED_SKILLS_DIR / "dev-plan" / "SKILL.md"}")
    text.include?("supersedes any `dev-plan` skill your session discovered elsewhere")
    text.include?("Edit files with your editor tool")
    text.include?("`typecheck`, `style` and `coverage`")
  end

  # dev#1377: the decisions record is the plan's, written once by its docs
  # node; a pass appending there conflicts with every other PR of the
  # plan. The rule sits in the work rule beside the editor, git and URL
  # sentences, so the rework pass's fix loop carries it too.
  test "the work rule keeps the pass out of docs/DECISIONS.md — the decision is the plan's Key decisions, written into the record once by the plan's docs node — and leaves the node's reference docs to the pass; a rework's fix loop carries the same sentence" do
    When
    build, = assemble(store, trusted: EVERYONE)
    rework_text, = assemble(store, trusted: EVERYONE, bases: [], rework: rework)

    Then "one rule, its sentences in order: the editor tool, git, the checkout, GitHub URLs, then the record"
    build.include?(
      "never as local filesystem paths. Do not edit `docs/DECISIONS.md`: the decision this node builds under is its plan's " \
        "Key decisions, and the plan's docs node carries them into the record once; the reference prose under `docs/` that " \
        "the node's In names is still yours to write.",
    )
    build.index("Edit files with your editor tool") < build.index("Do not edit `docs/DECISIONS.md`")
    rework_text.include?("Do not edit `docs/DECISIONS.md`")
  end

  # dev#1244: the pass's two ends, told to the agent in the brief's last
  # paragraph; the line it names is the one `Completion` reads.
  test "the instructions end on the pass's two ends: a PR from the changes, or a completed closure on a `Complete:` line; work elsewhere or work not done is not a completion, and the pass fails" do
    When
    text, = assemble(store, trusted: EVERYONE)

    Then
    text.end_with?("#{Dev::Plan::Brief::ENDS_RULE}\n")
    text.include?("end your final message with one line of its own, `Complete: <why the work already exists>`")
    text.include?("A node whose work belongs in another repository, or that you could not do, is not complete: do not write the line")
    text.include?("The pass then fails and a person reads it.")
    !text.include?("change nothing and say why in one paragraph")
    !text.include?("not planned")
  end

  test "the provenance gate: a blocker's Provides and an ancestor's sections enter only when their author is trusted on their repo, else the omission is spelled; PR text and sibling titles are never gated" do
    When "only dev#1072's author and the root's author are trusted"
    text, = assemble(store, trusted: [["b", "d3mlabs/dev"], ["root-author", "d3mlabs/plans"]])

    Then
    text.include?("<<<DEPENDENCY d3mlabs/dev#1071: Template>>>\nProvides:\n(omitted — its author has no write access on d3mlabs/dev;")
    text.include?("PR: #{PR_A}\nSummary:\nAdds the template.")
    text.include?("<<<PLAN d3mlabs/dev#1105: The head>>>\nTL;DR:\n(omitted — its author has no write access on d3mlabs/dev;")
    !text.include?("One paragraph.")
    text.include?("TL;DR:\nThe whole.")
    text.include?("- Template\n- Graph\n- Agent\n- Stub\n")
  end

  test "a root node has no ancestors, no siblings; a node without blockers or bases says so" do
    Given
    root_store = FakePlanStore.new.add("dev#7", title: "A bug", body: "# A bug\n\nFix it.\n")
    reach = Dev::Plan::GraphReader.new(store: root_store).reach(ref("dev#7"))

    When
    text = Dev::Plan::BriefAssembler.new(store: root_store, pull_requests: FakePullRequestReads.new({}), provenance: Dev::Plan::Provenance.new(issues: WriteHolders.new([])))
      .assemble(reach, reach.node(ref("dev#7")), bases: []).render

    Then
    text.include?("DEPENDENCIES — none: this node waits on nothing.")
    text.include?("BACKGROUND — none: this node is a plan of its own.")
    text.include?("implement only this node:\n(none)")
    text.include?("BASES — the checkout is the repository's default branch.")
  end

  # dev#1333: a rework's brief. The REWORK section stands where the bases
  # would, saying what the rebase came to; the instructions are the fix
  # loop's, ending on the push back under the PR — or, while the rebase
  # waits on conflicts, the resolution turn's alone.
  test "a rework's brief opens on the existing branch, carries the REWORK section in the bases' place with the rebase #{label}, and keeps the node, dependencies, background and siblings" do
    When
    text, = assemble(store, trusted: EVERYONE, bases: [], rework: rework(conflicts: conflicts, stopped: stopped))

    Then
    text.start_with?("You are dev, reworking one node of a plan on its existing branch in this repository checkout.")
    text.include?("REWORK — the checkout is ai/1075-build-node, the branch of PR https://github.com/d3mlabs/dev/pull/9, #{section}")
    !text.include?("BASES —")
    text.include?("NODE d3mlabs/dev#1075: Build node")
    text.include?("<<<DEPENDENCY d3mlabs/dev#1071: Template>>>")
    text.include?("<<<PLAN d3mlabs/dev#1105: The head>>>")
    text.include?("implement only this node:\n- Template\n")
    text.include?(Dev::Plan::Provenance::FENCE_RULE)

    Where
    label                          | conflicts                   | stopped | section
    "applied cleanly"              | []                          | false   | "rebased onto main cleanly."
    "stopped on two conflicts"     | ["lib/a.rb", "test/a.rb"]   | true    | "being rebased onto main: git stopped on 2 conflicts; these paths carry conflict markers:\n- lib/a.rb\n- test/a.rb"
    "continued after a resolution" | ["lib/a.rb"]                | false   | "rebased onto main — 1 conflict resolved in the turn before this one (lib/a.rb); the rebase is continued."
  end

  # dev#1339: a dispatched rework leaves the workflow changes the branch
  # carried uncommitted in the tree; the brief names them so the agent
  # neither reverts nor mistakes them for its own leftovers.
  test "a rework's REWORK section names the workflow files the pass left uncommitted in the tree, after the rebase's line, and says to leave them be — #{label}" do
    When
    text, = assemble(store, trusted: EVERYONE, bases: [], rework: rework(conflicts: conflicts, carried_workflows: [".github/workflows/ci.yml", ".github/workflows/release.yml"]))

    Then
    text.include?("#{section}\n\nThe PR's changes under `.github/workflows/` stand uncommitted in the tree — the surrounding tooling took them out of " \
      "the rebased commit and carries them to the PR as a patch, since the identity pushing this pass cannot push workflows. They are the PR's own: " \
      "leave them as they are unless the fix needs them changed, and do not revert them.\n- .github/workflows/ci.yml\n- .github/workflows/release.yml\n\n")

    Where
    label                          | conflicts    | section
    "after a clean rebase"         | []           | "rebased onto main cleanly."
    "after a resolved one"         | ["lib/a.rb"] | "rebased onto main — 1 conflict resolved in the turn before this one (lib/a.rb); the rebase is continued."
  end

  test "a rework carrying no workflow change says nothing of workflows in its REWORK section, stopped or not" do
    When
    clean, = assemble(store, trusted: EVERYONE, bases: [], rework: rework)
    stopped, = assemble(store, trusted: EVERYONE, bases: [], rework: rework(conflicts: ["lib/a.rb"], stopped: true))

    Then
    !clean.include?("stand uncommitted in the tree")
    !stopped.include?("stand uncommitted in the tree")
    clean.include?("rebased onto main cleanly.\n\n#{Dev::Plan::Provenance::FENCE_RULE}")
  end

  test "a rework's fix-loop instructions name every check and the work rules, and end on the one end: the tree pushed back under the PR, no PR opened, no `Complete:` line" do
    When
    text, = assemble(store, trusted: EVERYONE, bases: [], rework: rework)

    Then
    text.include?("The PR is red or was conflicting: run every check the repository configures")
    text.include?("`typecheck`, `style` and `coverage`")
    text.include?(Dev::Plan::Brief::WORK_RULE)
    text.end_with?("#{Dev::Plan::Brief::REWORK_ENDS_RULE}\n")
    text.include?("Do not open a PR and do not write a `Complete:` line: a rework never closes the node.")
    !text.include?(Dev::Plan::Brief::ENDS_RULE)
    !text.include?(Dev::Plan::Brief::RESOLUTION_RULE)
  end

  test "a stopped rebase's brief carries the resolution rules alone: resolve in place, never merge the base in, no `--continue`, no `dev` verb while a marker is in the tree; neither the fix loop nor an end" do
    When
    text, = assemble(store, trusted: EVERYONE, bases: [], rework: rework(conflicts: ["lib/a.rb"], stopped: true))

    Then
    text.end_with?("#{Dev::Plan::Brief::RESOLUTION_RULE}\n")
    text.include?("Never merge the base into the branch.")
    text.include?("Do not run `git rebase --continue`, `--abort` or `--skip`")
    text.include?("Run no `dev` verb and none of the repository's checks while a marker is in the tree")
    text.include?("a marker left fails the pass with the branch as it was")
    !text.include?("run every check the repository configures")
    !text.include?(Dev::Plan::Brief::REWORK_ENDS_RULE)
    !text.include?(Dev::Plan::Brief::ENDS_RULE)
  end

  test "a diff past the budget is cut, with the PR's URL left for the rest" do
    Given
    long = "+" * (Dev::Plan::Brief::DIFF_BUDGET + 10)
    brief = Dev::Plan::Brief.new(
      node: Dev::Plan::Node.new(ref: ref("dev#1"), title: "T", body: Dev::Plan::Body.parse("# T\n", owner_repo: "d3mlabs/dev")),
      dependencies: [Dev::Plan::Brief::Dependency.new(
        ref: ref("dev#2"), title: "D", provides: "- `x` — y",
        pull_request: Dev::Plan::Brief::PullRequestContext.new(url: PR_A, summary: "S", diff: long),
      )],
      ancestors: [], siblings: [], bases: [],
    )

    When
    text = brief.render

    Then
    text.include?("(diff cut at #{Dev::Plan::Brief::DIFF_BUDGET} characters — the rest is at #{PR_A})")
    !text.include?(long)
  end
end
