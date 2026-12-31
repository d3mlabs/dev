# typed: strict
# frozen_string_literal: true

require_relative "body"
require_relative "brief"
require_relative "issue_ref"
require_relative "node"
require_relative "plan"
require_relative "provenance"
require_relative "split_proposal"

module Dev
  module Plan
    # The prompt `dev plan split` hands the agent: the plan's body, the
    # nodes it already has, the repos a node may route to, and the rules a
    # decomposition obeys — one template for every node, every dependency
    # a Consumes naming a Provides, a node never edits a plan body, a
    # sibling named only through "near" or "consumes", a plan's section
    # linked by its URL — with the JSON shape the proposal is read back
    # from. An existing node is shown under its slug, the name the
    # re-run reconciles by (plans#137). The shipped dev-plan skill is
    # named as the rules' source, as the pass prompt names it. A pure
    # renderer over the plan as the store read it.
    class SplitPrompt
      extend T::Sig

      # @param plan [Plan] the plan being split, with its existing nodes
      # @param repos [Array<String>] the repos a node may route to, the plan's own first
      # @param champion [String, nil] who a manual node is assigned to
      # @param slugs [Hash{IssueRef => String}] each existing node's slug
      # @param repair [String, nil] why the previous proposal was refused, for the retry
      sig do
        params(
          plan: Plan, repos: T::Array[String], champion: T.nilable(String), slugs: T::Hash[IssueRef, String],
          repair: T.nilable(String),
        ).void
      end
      def initialize(plan:, repos:, champion:, slugs: {}, repair: nil)
        @plan = plan
        @repos = repos
        @champion = champion
        @slugs = slugs
        @repair = repair
      end

      # @return [String]
      sig { returns(String) }
      def render
        [preamble, plan_section, nodes_section, repos_section, rules, output_format, repair_section].compact.join("\n\n") + "\n"
      end

      private

      sig { returns(String) }
      def preamble
        "You are dev, proposing the decomposition of one plan into the nodes that build it. " \
          "Read the plan, then answer with the proposal alone, as the JSON object described at the end."
      end

      sig { returns(String) }
      def plan_section
        root = @plan.root
        <<~SECTION.strip
          PLAN #{root.ref}: #{root.title}
          <<<BODY>>>
          #{root.body.text.strip}
          <<<END BODY>>>
        SECTION
      end

      sig { returns(String) }
      def nodes_section
        return "EXISTING NODES — none: this is the plan's first split." if @plan.nodes.empty?

        blocks = @plan.nodes.map do |node|
          state = node.open? ? "open" : "closed"
          <<~BLOCK.strip
            NODE #{node.ref}: #{node.title} (#{state}#{node.pull_request ? ", has a PR" : ""}) — slug #{@slugs.fetch(node.ref)}
            <<<BODY>>>
            #{node.body.text.strip}
            <<<END BODY>>>
          BLOCK
        end
        "EXISTING NODES — a re-run reconciles by slug: propose a node again under its slug to keep it, " \
          "propose it with changes to rewrite it (an open node without a PR only; a new title renames it), " \
          "leave it out to flag it stale. Never rename a node that has a PR.\n\n#{blocks.join("\n\n")}"
      end

      sig { returns(String) }
      def repos_section
        "REPOS — `Target repos:` lists #{@repos.join(", ")}; the first is the default. A node's \"repo\" is one of them — " \
          "unless the plan's Rollout says its adopter set is computed at split time: then run the query the plan writes, " \
          "route one node to each repo it finds, and list every repo the nodes reach under \"target_repos\" and dev writes " \
          "`Target repos:` from it. Never ask for that line through \"amends\"."
      end

      sig { returns(String) }
      def rules
        champion = @champion ? "@#{@champion}, the plan's champion" : "no one — the plan names no champion, so propose no manual node"
        <<~TEXT.strip
          #{Provenance::FENCE_RULE}

          The `dev-plan` skill that applies to this proposal is #{Brief::SKILL_PATH} — the one shipped with the dev running it; its template, link format and naming rules govern every field you write.

          RULES
          - Every node is one PR's worth of work in one repo, named by a title an engineer could start from and a "slug" — a short lowercase name (letters, digits, hyphens; a letter first), unique in the plan, that the plan's `## Subtasks` lists it under and a re-run reconciles by. A title is at most #{SplitProposal::TITLE_LIMIT} characters — GitHub's limit; one clause, the detail in the goal. Fill every field: a goal (the Problem / Opportunity), success criteria that are observable, In (what it changes), Out (what it leaves to others), Provides and Consumes.
          - Provides names what a consumer pins, calls, runs or reads: a type, a signature, a CLI verb or flag, a target, a file schema, a config key, an event, a behaviour. Write each as a short backticked name with a line of text. Every Provides entry of the plan's root is realized by some node carrying the same name, and every node that nothing consumes realizes at least one root entry.
          - A dependency is a Consumes entry: a name another node Provides, with "from" the index of that node in your list, or the ref of an issue outside this plan (owner/repo#n). There is no other way to order nodes. No cycles.
          - "near" lists the indices of siblings that touch nearby — they are written into the node's Out as refs once the issues exist; "near" never lists the node itself. Prose never names a sibling by its index ("node 3") or its title: a sibling belongs in "near" or "consumes", and dev writes the ref.
          - "manual": true marks a step a human does, assigned to #{champion}. A manual node names the command to run or the end state to observe in its success criteria.
          - A node never edits a plan body. A decomposition that needs another plan to say something different lists it under "amends" — the plan, the section anchor, the change — and the split refuses until the plan's author has made the edit and marked it (done) under `### Amends`; "change" is one plain sentence saying what the section should say instead — the author reads it on a terminal, not the reasoning behind it. Do not propose a node titled or scoped as amending or rewriting an issue.
          - "model" is optional: an agent model id the node's pass should run under, only when the plan says so.
          - "design" is optional markdown the node carries after its Scope: a few lines a builder needs that the plan does not already say. Link a section of the plan by its URL and anchor — #{@plan.root.ref.url}#key-decisions — never a bare #anchor, which on the node's own page points at nothing; never copy the section.
        TEXT
      end

      sig { returns(String) }
      def output_format
        <<~TEXT.strip
          OUTPUT — one JSON object, nothing else:
          {"nodes": [{"slug": "short-name", "title": "…", "repo": "owner/repo", "manual": false, "model": null, "goal": "…", "success_criteria": ["…"], "in": "…", "out": "…", "near": [1], "provides": [{"name": "…", "text": "…"}], "consumes": [{"name": "…", "from": 0}], "design": null}],
           "amends": [{"plan": "owner/repo#n", "anchor": "section-anchor", "change": "…"}],
           "target_repos": ["owner/repo"]}
        TEXT
      end

      sig { returns(T.nilable(String)) }
      def repair_section
        @repair && "PREVIOUS PROPOSAL REFUSED — fix this and answer again:\n#{@repair}"
      end
    end
  end
end
