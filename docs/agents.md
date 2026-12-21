# Agents: plans, skills, learnings

dev carries three agent-facing features: plans as GitHub issues, skill
distribution, and org learnings. All work without a `dev.yml`.

## dev plan

The GitHub issue is the canonical plan; the local
`.cursor/plans/gh-<n>-<slug>.plan.md` is a working copy with an
`<!-- ai-flow … -->` header linking the two.

| Verb | What it does |
|---|---|
| `dev plan new "<title>" [--blank] [--org] [--parent <ref>] [--blocked-by <ref>]...` | Create an issue and a linked plan. Templated from the repo's `.github/ISSUE_TEMPLATE/plan.md` when present, else dev's bundled tech-design template; `--blank` scaffolds only the title. `--parent` makes it a native sub-issue of that plan and prefills Background with the parent's anchors and Out with its other children; each `--blocked-by` adds a blocked-by edge and a Consumes placeholder. A dev-managed mirror that lacks the Scope subsections draws a warning naming them. |
| `dev plan link <n> [<file>]` / `link <file>` `[--parent <ref>] [--blocked-by <ref>]...` | Attach a draft to an existing issue, or create an issue from it; placed the same way. |
| `dev plan pull <n> [--merge]` | Fetch the issue body; 3-way merge when both sides changed. A split plan's native sub-issues (open/closed, assignee, blocked-by) are rendered under the body as a read-only section, refreshed on every pull. |
| `dev plan push [<file>\|<n>]` | Update the issue body. Refuses to overwrite newer remote edits. Never sends the sub-issues section. |
| `dev plan status` | clean / ahead / behind / diverged, per linked plan. |
| `dev plan graph <ref> [--subtree] [--deep] [--check] [--json]` / `graph --org […]` | The plan's DAG read off GitHub: every node in topological order with its derived state, blockers and links, the ready set, the check findings. See [The graph](#the-graph). |
| `dev plan init` | Write or refresh the plan template mirror at `.github/ISSUE_TEMPLATE/plan.md`. Only a mirror still carrying dev's marker comment is overwritten; drop the marker to customize. |

`--org` targets the org plans repo (the `plans_repo` setting) instead of
the current repo.

The template is the same at every level of a plan tree. Its `### Scope`
carries four fixed subsections — `#### In`, `#### Out`, `#### Provides`,
`#### Consumes` — and an optional `### Amends` heading. A Provides entry
names a contract (`` `name` — what it is ``); a Consumes entry names one it
takes from another issue (`` `name` — <ref> ``), and that issue is a
blocked-by edge of the plan. A body carrying the subsections is templated;
one without them builds and orders by edge but cannot be consumed by name.

A ref is `n`, `#n`, `repo#n`, `owner/repo#n` or an issue URL; a bare `n`
is in the repo the verb targets, `repo#n` in that `repo` under the
`default_org` setting — the org a bare `dev clone <repo>` expands under —
or, with none set, under the target repo's owner (`plans#104`,
`ai-flow#253`). The parent and the edges are the two facts GitHub
holds that `gh` has no verb for, so `dev plan` writes them, at the moment the
issue is born, and names them on the confirmation line (`✓ created o/r#m
(url) — sub-issue of o/r#n — blocked by o/r#a, o/r#b`). What `gh issue
create`/`edit` already set — milestone, labels, assignees, project fields —
stays with `gh`. A placement write the API refuses after the issue exists
raises `PlacementError` naming the issue, which is created and linked.

For auto-push on save, add a Cursor `afterFileEdit` hook to
`.cursor/hooks.json` running `dev plan hook-after-edit`; it no-ops unless
the edited file is a linked plan. What happens to a plan once it is an
issue — `/ask`, `/edit`, `/split`, `/build` — is ai-flow's side:
[plan-lifecycle.md](https://github.com/d3mlabs/ai-flow/blob/HEAD/docs/plan-lifecycle.md).

### The graph

A plan is a DAG GitHub already holds: its sub-issues are the nodes, their
`blocked_by` edges the order. `dev plan graph <ref>` reads it on every
call and derives each node's state from GitHub alone — how the issue was
closed, its PR, its labels, its edges — so there is no state file and a
restarted driver sees the same graph.

```bash
dev plan graph 106                    # a plan: its sub-plans as nodes, each state derived from its own nodes
dev plan graph 106 --deep             # every leaf under every sub-plan, each sub-plan checked too
dev plan graph ai-flow#253            # a leaf: itself plus everything it waits on, across plans
dev plan graph 95 --subtree           # the subtree alone; a blocker outside it waits in place
dev plan graph 104 --check            # the validity rules; non-zero on any failure
dev plan graph 106 --json | jq .ready # the snapshot, for a driver or a dashboard
dev plan graph --org                  # every open plan of the org plans repo as a node
```

What `<ref>` shows is its **reach**: the ref's subtree plus, transitively,
every node its nodes are blocked by, in whatever plan. A node outside the
subtree is labelled with its plan — `ai-flow#252  Executor port (plans#105)`.
`--subtree` narrows what is shown to the subtree, not what is read: the
external blocker is still loaded, and the node waiting on it reads
`blocked by ai-flow#252 (ready)`. A sub-plan (an issue with sub-issues)
is one node of its parent, its state derived from its own nodes;
`--deep` lists its nodes under it instead. `--org` roots the graph at
every open plan of the org plans repo and takes no ref.

| State | Derived from |
|---|---|
| `done` | closed as completed, or its PR merged; a sub-plan: every node done or no_changes |
| `no_changes` | closed as not planned |
| `built` | an open PR on its `ai/<n>-…` branch |
| `running` / `queued` | its run is in progress / accepted and waiting — the executor's fact |
| `held` | the `held` label on the node, or on its plan's root (*held by its plan*) |
| `failed` / `busy` | its latest run failed / ended in the node job's busy exit — the executor's fact |
| `blocked` | a blocker that is none of done, no_changes, built; each named with why |
| `manual` | the `manual` label, nothing left to wait for |
| `ready` | open, unblocked, nothing dispatched |

A blocker that is `built` is a base, not a wait: its dependent stacks on
the open PR. `held` and `busy` are distinct — a label a human set, and an
exit the node job took because another pass held its workspace. Runs are
the executor's facts: until `Plan::Executor` (dev#1077) supplies them the
graph shows none, and a node is never `running`, `queued`, `failed` or
`busy` here.

`--check` applies the validity rules to the ref's plan (each sub-plan
too under `--deep`, every open plan under `--org`), reporting each
finding and ending non-zero on any failure. Failures: a staged
`## Subtasks` spec; a `blocked_by` cycle; a Consumes entry with no
matching Provides on a `blocked_by` target, or naming an opaque issue; a
templated node with an empty goal, Success criteria or Provides; a manual
node naming neither a command nor an observable end state; a root
Provides entry no child realizes; a sink (a node no sibling waits on)
whose Provides realizes no root entry; a child routed outside
`Target repos:`; an `### Amends` entry without its *(done <date>)* mark;
an issue the caller cannot read. Notices: an opaque node; a node whose
title or In reads as editing a plan body; a templated leaf with several
Provides entries and a human step in its Rollout; a `Target repos:`
entry no child routes to; a manual node with no assignee; an edge to an
issue outside the plan; a node closed as completed with no PR.

The rules read the `### Scope` subsections — In, Out, Provides, Consumes
— that the plan template fixes (dev#1071). A body without them is
*opaque*: it builds and orders by edge, and `--check` reports it as a
notice with no contract to check.

`--json` prints the snapshot alone on stdout, nothing else, for a program
to read. Schema `dev-plan-graph/1`:

```json
{
  "schema": "dev-plan-graph/1",
  "plan": "d3mlabs/plans#95",
  "nodes": [
    { "ref": "d3mlabs/ai-flow#252", "title": "Executor port", "repo": "d3mlabs/ai-flow",
      "plan": "d3mlabs/plans#105", "state": "ready", "reason": null, "depth": 0,
      "manual": false, "templated": true, "sub_plan": false, "external": true,
      "blocked_by": [], "pr": null, "run": null, "assignees": [] }
  ],
  "ready": ["d3mlabs/ai-flow#252"],
  "critical_path": ["d3mlabs/ai-flow#231", "d3mlabs/ai-flow#253"],
  "checks": [{ "level": "notice", "ref": "d3mlabs/ai-flow#253", "message": "…" }]
}
```

`depth` is the longest blocker chain under the node, for ordering;
`critical_path` the longest chain among the shown nodes; `external` marks
a node outside the ref's subtree. The code is `Dev::Plan`: `Plan`,
`Node`, `Edge`, `State`, `Reach`, the derivation and the `Plan::Store`
port form a core that requires only itself and the standard library;
`GitHubStore` (one GraphQL query per plan through `gh api graphql`) is
its first adapter.

## Skills

A skill is a `SKILL.md` directory an agent loads on demand. dev links
skills from three sources, refreshed on `dev up`, `dev deps install` and
`dev plan`:

| Source | Lands at | Scope |
|---|---|---|
| dev's own (`share/cursor-skills/*`) | `~/.cursor/skills/<name>` | machine |
| the org knowledge repo's `skills/*` | `~/.cursor/skills/<name>` | machine |
| packages in the project's lock that ship `skills/*/SKILL.md` — the gem set, and every pin a tree integration placed in the store (`gh`, `steam`, `wwise`, `cmake`) | `.agents/skills/dev/<integration>/<package>/<skill>` | project |

A package states its skills one way whatever channel brought it:
`skills/<name>/SKILL.md` at its root. Package skills are keyed by
integration and package, so two ecosystems shipping a `tdd` skill both
load. The links are repointed on a version bump and pruned when a package
leaves the lock; a pin held in an environment this machine is not has no
tree here and links nothing. `.agents/skills/dev/` ignores itself;
everything else under `.agents/skills/` is the repo's own.

```bash
dev skills status [--json]   # every link, grouped by source, with package and version
dev skills sync              # re-link from what each source declares now
```

## Org learnings

A learning is a lesson distilled from feedback: an index line an agent
always sees, pointing at a detail skill it loads when relevant. Two tiers:

**Repo learnings** are committed: `.cursor/rules/learnings-index.mdc` (one
line per learning) and `.cursor/skills/learnings/<slug>/SKILL.md`. Every
checkout has them by construction. Capture goes through the
`capture-learning` skill in a Cursor session or ai-flow's `/learn`, both
landing as proposal PRs.

**Org learnings** live in the org knowledge repo (the `knowledge_repo`
setting). dev keeps a cache at `~/.local/share/dev/knowledge`, refreshes it
on the hooks above with a short timeout (serving the cache when offline),
links its skills machine-wide, and renders the index's invariants section
into each project as a symlink at `.cursor/rules/org-invariants.mdc`. One
refresh updates every project on the machine. Without the setting there is
no org sync.

```bash
dev learnings sync          # refresh now, blocking
dev learnings status        # what is cached, rendered, linked
dev learnings invariants    # print the invariants block (for prompt builders)
dev learnings init [--org | --gitignore]
```

`init` scaffolds an empty repo-tier index and writes dev's `.gitignore`
lines ([the list](gitignore.md)), warning if a line of yours gitignores
what dev commits, or with `--org` the knowledge-repo layout. An existing
index is left untouched.

An agent-runner workflow runs `dev learnings sync` explicitly before
starting agent sessions, so they never start on stale invariants.

## What an adopting repo gitignores

The agent modules materialize three paths that must never be committed:
`.cursor/rules/org-invariants.mdc`, `.agents/skills/dev/` and
`.cursor/plans/`. They are part of dev's managed footprint, which `dev
learnings init --gitignore` writes and `dev learnings status` checks;
`dev skills status` and `dev plan status` each warn for their own path.
The full list, agent links and activation state together:
[What dev writes into a checkout](gitignore.md).

Tracked: `.cursor/rules/learnings-index.mdc`, `.cursor/skills/**`, and any
repo-own `.agents/skills/<name>/`. `dev learnings status` and `dev
learnings init` warn when a pattern of yours (`.cursor/` as a whole) covers
the learnings index or skills, naming the line to narrow.
