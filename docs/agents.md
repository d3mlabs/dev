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

A ref is `n`, `#n`, `owner/repo#n` or an issue URL; a bare `n` is in the
repo the verb targets. The parent and the edges are the two facts GitHub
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
