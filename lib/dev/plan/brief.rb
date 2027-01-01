# typed: strict
# frozen_string_literal: true

require "dev/skills/layout"
require_relative "completion"
require_relative "issue_ref"
require_relative "node"
require_relative "provenance"

module Dev
  module Plan
    # The prompt a node's pass hands the agent (plans#104, *what a node job
    # receives*): the node's own body, each blocker's Provides and its PR's
    # summary and diff, the ancestors' TL;DR and Key decisions as
    # background, the siblings' titles as out of scope, the base refs the
    # checkout stands on — and nothing from comments. A pure renderer over
    # what the assembler read: every omission the provenance gate made is
    # spelled where the text would have been, so the agent knows what it
    # was not given and a maintainer knows what to quote.
    #
    # A rework pass (dev#1333) hands the same brief with a rebase section
    # in the bases' place: the PR whose branch the pass stands on, the
    # base it was rebased onto, and — while the rebase waits on the agent
    # — the unmerged paths and the rules of resolving them, the only work
    # of that turn; once continued, the fix loop's instructions end in
    # a push to the same branch, never a PR or a completion.
    class Brief
      extend T::Sig

      # A diff longer than this is cut, with the PR's URL left for `gh pr
      # diff`: a brief is a prompt, not a mirror of the dependency.
      DIFF_BUDGET = 120_000

      # The `dev-plan` skill the pass is instructed by: the one shipped with
      # the dev that runs it — a checkout's under `bin/dev`, the installed
      # tree's otherwise — named so it wins over whatever copy the agent's
      # session discovered (a `~/.cursor/skills` link points at the
      # installed dev, stale against a checkout's).
      SKILL_PATH = T.let((Dev::Skills::Layout::SHIPPED_SKILLS_DIR / "dev-plan" / Dev::Skills::Layout::SKILL_FILE).to_s, String)

      # What the brief says where a gated body would have been.
      OMITTED = "(omitted — its author has no write access on %<repo>s; a maintainer can quote the relevant parts " \
        "in the node's body)"

      # The pass's two ends (dev#1244), as the agent is told them: the
      # changes it leaves become a PR; a node whose work already exists
      # here is closed as completed on the `Complete:` line alone, read
      # by `Plan::Completion` off the last line of its final message. A
      # pass that leaves neither fails, and the brief says so, so the
      # agent never writes the line for work it did not find done.
      ENDS_RULE = T.let(
        "This pass has two ends. Changes you leave in the tree become a PR. The node is complete without a PR " \
          "only when its work already exists in this repository without a change from you: then change nothing and end " \
          "your final message with one line of its own, `#{Completion::PREFIX} <why the work already exists>` — the node " \
          "is closed as completed under that reason. A node whose work belongs in another repository, or that you could " \
          "not do, is not complete: do not write the line; say what stopped the pass and stop. The pass then fails and a " \
          "person reads it.".freeze,
        String,
      )

      # How the agent works in the tree, whatever the pass. The decisions
      # record is the plan's to write, once, through its docs node
      # (dev#1377): a pass appending an amendment there conflicts with
      # every other open PR of its plan at the same lines, and each
      # conflict spends a rework pass.
      WORK_RULE = "Edit files with your editor tool — a shell that rewrites files (a `python3 - <<EOF` script, `sed -i`) " \
        "hides the change from the stream and fails silently when its match misses; the shell is for running things. Do " \
        "not create commits, branches, or PRs — the surrounding tooling owns git. Work only inside this checkout. In any " \
        "text destined for GitHub, reference files as GitHub URLs (https://github.com/<owner>/<repo>/blob/HEAD/<path>), " \
        "never as local filesystem paths. Do not edit `docs/DECISIONS.md`: the decision this node builds under is its " \
        "plan's Key decisions, and the plan's docs node carries them into the record once; the reference prose under " \
        "`docs/` that the node's In names is still yours to write."

      # What a rework's agent is told instead (dev#1333): the tree it is
      # handed is the PR's branch, rebased; what it leaves is pushed there.
      REWORK_ENDS_RULE = T.let(
        "This pass has one end: the tree as you leave it is pushed to the PR's branch under the same PR — whether or not " \
          "you changed anything, since the rebase moved its head. Do not open a PR and do not write a `#{Completion::PREFIX}` " \
          "line: a rework never closes the node.".freeze,
        String,
      )

      # The rules of the turn a stopped rebase waits on: resolve in place
      # and nothing else. In d3mlabs/dev a worktree with conflict markers
      # *is* dev, so no `dev` verb runs until the markers are gone.
      RESOLUTION_RULE = "Resolve each conflict in place in the working tree so the file reads as this node intends on top of " \
        "the base, keeping both sides' intent, and remove every conflict marker (`<<<<<<<`, `=======`, `>>>>>>>`). Never " \
        "merge the base into the branch. Do not run `git rebase --continue`, `--abort` or `--skip`, and do not stage or " \
        "commit: the surrounding tooling stages the tree and continues the rebase when your turn ends. Run no `dev` verb and " \
        "none of the repository's checks while a marker is in the tree — in this repository the tree may be the tool itself, " \
        "and a marker is a syntax error; the checks run in the turn after the rebase is continued. End your turn once every " \
        "listed path reads clean; a marker left fails the pass with the branch as it was."

      # A rework as the brief renders it (dev#1333): the PR whose branch
      # the pass stands on, the base it was rebased onto, the unmerged
      # paths the rebase stopped on — waiting on the agent now
      # (`stopped`), or resolved and continued — the workflow files the
      # pass took out of the rebased commit and left uncommitted in the
      # tree (dev#1339), and what the turn is for.
      class Rework < T::Struct
        const :pull_request_url, String
        const :branch, String
        const :base, String
        const :conflicts, T::Array[String]
        # Whether the rebase is waiting in the tree: the turn is the
        # resolution alone.
        const :stopped, T::Boolean
        # The paths under `.github/workflows/` whose change the branch
        # carried, standing uncommitted in the tree: the pass carries them
        # as its patch, and the agent is told not to take them for its own
        # leftovers.
        const :carried_workflows, T::Array[String], default: []
      end

      # A blocker's PR as the brief splices it.
      class PullRequestContext < T::Struct
        const :url, String
        const :summary, String
        const :diff, String
      end

      # One blocker: its Provides (nil when the gate omitted it) and its PR
      # (nil when it was closed without one, or the store read none).
      class Dependency < T::Struct
        const :ref, IssueRef
        const :title, String
        const :provides, T.nilable(String)
        const :pull_request, T.nilable(PullRequestContext)
      end

      # One ancestor — the parent first, then its parent — with the two
      # sections the brief reads as background (nil when the gate omitted
      # them).
      class Ancestor < T::Struct
        const :ref, IssueRef
        const :title, String
        const :tldr, T.nilable(String)
        const :key_decisions, T.nilable(String)
      end

      # @param node [Node] the node being built
      # @param dependencies [Array<Dependency>] its blockers, in edge order
      # @param ancestors [Array<Ancestor>] its parent chain, nearest first
      # @param siblings [Array<String>] the titles of its plan's other nodes
      # @param bases [Array<String>] the refs the checkout stands on
      # @param rework [Rework, nil] the rework the pass is, when it is one
      sig do
        params(
          node: Node, dependencies: T::Array[Dependency], ancestors: T::Array[Ancestor], siblings: T::Array[String],
          bases: T::Array[String], rework: T.nilable(Rework),
        ).void
      end
      def initialize(node:, dependencies:, ancestors:, siblings:, bases:, rework: nil)
        @node = node
        @dependencies = dependencies
        @ancestors = ancestors
        @siblings = siblings
        @bases = bases
        @rework = rework
      end

      # @return [String] the prompt
      sig { returns(String) }
      def render
        rework = @rework
        [
          preamble, node_section, dependencies_section, background_section, out_of_scope_section,
          rework ? rework_section(rework) : bases_section,
          rework ? rework_instructions(rework) : instructions,
        ].join("\n\n") + "\n"
      end

      private

      sig { returns(String) }
      def preamble
        return "You are dev, implementing one node of a plan in this repository checkout." if @rework.nil?

        "You are dev, reworking one node of a plan on its existing branch in this repository checkout."
      end

      sig { returns(String) }
      def node_section
        <<~SECTION.strip
          NODE #{@node.ref}: #{@node.title}
          <<<BODY>>>
          #{@node.body.text.strip}
          <<<END BODY>>>
        SECTION
      end

      sig { returns(String) }
      def dependencies_section
        return "DEPENDENCIES — none: this node waits on nothing." if @dependencies.empty?

        blocks = @dependencies.map { |dependency| dependency_block(dependency) }
        "DEPENDENCIES — what this node builds on, each merged or open as a PR on a base below:\n\n#{blocks.join("\n\n")}"
      end

      sig { params(dependency: Dependency).returns(String) }
      def dependency_block(dependency)
        lines = ["<<<DEPENDENCY #{dependency.ref}: #{dependency.title}>>>"]
        lines << "Provides:"
        lines << (dependency.provides || format(OMITTED, repo: dependency.ref.owner_repo))
        pull_request = dependency.pull_request
        if pull_request
          lines << "PR: #{pull_request.url}"
          lines << "Summary:"
          lines << pull_request.summary.strip
          lines << "Diff:"
          lines << bounded_diff(pull_request)
        else
          lines << "PR: none (closed without one, or not yet on GitHub)"
        end
        lines << "<<<END DEPENDENCY>>>"
        lines.join("\n")
      end

      sig { params(pull_request: PullRequestContext).returns(String) }
      def bounded_diff(pull_request)
        diff = pull_request.diff
        return diff.strip if diff.size <= DIFF_BUDGET

        "#{T.must(diff[0, DIFF_BUDGET]).rstrip}\n(diff cut at #{DIFF_BUDGET} characters — the rest is at #{pull_request.url})"
      end

      sig { returns(String) }
      def background_section
        return "BACKGROUND — none: this node is a plan of its own." if @ancestors.empty?

        blocks = @ancestors.map { |ancestor| ancestor_block(ancestor) }
        "BACKGROUND — the plan this node belongs to (its parent first, then its ancestors):\n\n#{blocks.join("\n\n")}"
      end

      sig { params(ancestor: Ancestor).returns(String) }
      def ancestor_block(ancestor)
        omitted = format(OMITTED, repo: ancestor.ref.owner_repo)
        <<~BLOCK.strip
          <<<PLAN #{ancestor.ref}: #{ancestor.title}>>>
          TL;DR:
          #{(ancestor.tldr || omitted).strip}
          Key decisions:
          #{(ancestor.key_decisions || omitted).strip}
          <<<END PLAN>>>
        BLOCK
      end

      sig { returns(String) }
      def out_of_scope_section
        listing = @siblings.empty? ? "(none)" : @siblings.map { |title| "- #{title}" }.join("\n")
        "OUT OF SCOPE — sibling nodes of the same plan, each built by its own pass; implement only this node:\n#{listing}"
      end

      sig { returns(String) }
      def bases_section
        return "BASES — the checkout is the repository's default branch." if @bases.empty?

        "BASES — the checkout stands on these refs, the dependencies' PR heads:\n#{@bases.map { |base| "- #{base}" }.join("\n")}"
      end

      # The rework in the bases' place: the PR and its branch, the base
      # the rebase went onto, and its conflicts — waiting on the agent, or
      # resolved by the turn before.
      #
      # @param rework [Rework]
      # @return [String]
      sig { params(rework: Rework).returns(String) }
      def rework_section(rework)
        head = "REWORK — the checkout is #{rework.branch}, the branch of PR #{rework.pull_request_url}, "
        if rework.stopped
          paths = rework.conflicts.map { |path| "- #{path}" }.join("\n")
          return "#{head}being rebased onto #{rework.base}: git stopped on #{count(rework.conflicts, "conflict")}; " \
            "these paths carry conflict markers:\n#{paths}"
        end

        rebased = if rework.conflicts.empty?
          "#{head}rebased onto #{rework.base} cleanly."
        else
          "#{head}rebased onto #{rework.base} — #{count(rework.conflicts, "conflict")} resolved in the turn before this one " \
            "(#{rework.conflicts.join(", ")}); the rebase is continued."
        end
        [rebased, carried_workflows_note(rework)].compact.join("\n\n")
      end

      # The workflow changes the pass left uncommitted in the tree
      # (dev#1339), named so the agent leaves them be: they are the PR's
      # own, carried by the pass as its patch, not a leftover to revert.
      #
      # @param rework [Rework]
      # @return [String, nil] nil when the pass carried none
      sig { params(rework: Rework).returns(T.nilable(String)) }
      def carried_workflows_note(rework)
        return nil if rework.carried_workflows.empty?

        paths = rework.carried_workflows.map { |path| "- #{path}" }.join("\n")
        "The PR's changes under `.github/workflows/` stand uncommitted in the tree — the surrounding tooling took them out of " \
          "the rebased commit and carries them to the PR as a patch, since the identity pushing this pass cannot push " \
          "workflows. They are the PR's own: leave them as they are unless the fix needs them changed, and do not revert them.\n" \
          "#{paths}"
      end

      # @param rework [Rework]
      # @return [String] the resolution's rules while the rebase waits; the
      #   fix loop's, ending in a push, once continued
      sig { params(rework: Rework).returns(String) }
      def rework_instructions(rework)
        return [Provenance::FENCE_RULE, skill_rule, RESOLUTION_RULE].join("\n\n") if rework.stopped

        [
          Provenance::FENCE_RULE, skill_rule,
          "The PR is red or was conflicting: run every check the repository configures — its tests, and where `dev` lists them, " \
            "`typecheck`, `style` and `coverage` (the coverage gate judges the lines changed against the report the full test " \
            "run wrote; run it after the whole suite, not one file) — and fix what fails so the PR comes back green, keeping " \
            "the node implemented as its body says. #{WORK_RULE}",
          REWORK_ENDS_RULE,
        ].join("\n\n")
      end

      sig { returns(String) }
      def instructions
        [
          Provenance::FENCE_RULE, skill_rule,
          "Implement the node completely: code, tests, and any documentation it calls for. Follow the repository's conventions " \
            "and run every check it configures — its tests, and where `dev` lists them, `typecheck`, `style` and `coverage` " \
            "(the coverage gate judges the lines you changed against the report the full test run wrote; run it after the " \
            "whole suite, not one file); the PR is green only when they all pass. #{WORK_RULE}",
          ENDS_RULE,
        ].join("\n\n")
      end

      sig { returns(String) }
      def skill_rule
        "The `dev-plan` skill that applies to this pass is #{SKILL_PATH} — the one shipped with the dev running it; it " \
          "supersedes any `dev-plan` skill your session discovered elsewhere. A dev checkout's own copy under share/ is this " \
          "pass's work product, not its instruction, unless that checkout is the dev running."
      end

      # @param items [Array<String>]
      # @param noun [String]
      # @return [String] `N noun(s)`
      sig { params(items: T::Array[String], noun: String).returns(String) }
      def count(items, noun)
        "#{items.size} #{noun}#{"s" unless items.size == 1}"
      end
    end
  end
end
