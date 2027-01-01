---
name: dev-plan
description: >-
  MUST be used whenever a GitHub issue that work will be built from is
  read, discussed, corrected or commented on — any issue, not only one
  carrying the plan template: a bug, a chore, a sub-issue, a plan in the
  org plans repo (d3mlabs/plans) — or when an issue is filed that a plan
  should own. Also covers the `dev plan` CLI: canonizing/linking a plan,
  pulling or pushing any issue's body, loading an issue as a plan,
  addressing feedback (e.g. "load issue 123 as a plan", "push this plan",
  "fix the text of dev#1061", "what about this in relation to plans#93").
---

# dev plan: Cursor plans ⇄ GitHub issues

The GitHub issue is the canonical plan. The local plan file is a transient
working copy at `.cursor/plans/gh-<issue-number>-<slug>.plan.md` (gitignored).
The `dev plan` CLI is the only correct way to sync the two — it enforces a
conflict guard so local content can never clobber newer remote edits.

## Verb mappings

| User intent | Action |
|---|---|
| "load issue 123 as a plan" / "open issue 123 as a plan" / "load ai-flow#268 as a plan" | `dev plan pull <ref>` — `dev plan pull 123`, or any ref form for an issue of another repo (`dev plan pull ai-flow#268` from the dev checkout writes `gh-ai-flow-268-<slug>.plan.md`) — then open the file it reports (under `.cursor/plans/`) |
| "push this plan" / "sync this plan to GitHub" | `dev plan push` (add the ref or file path if several plans are linked, e.g. `dev plan push 123` or `dev plan push ai-flow#268`; `--org` makes a bare number the org plans repo's). A plan with sub-issues reports the nodes whose linked sections the edit changed and refuses under a dispatched or running one; `--force` pushes anyway, and a `held` plan is never refused. After the update the push runs `graph --check` over the issue's reach and prints each failure as a notice — fix the body and push again; the push itself stands |
| "canonize this plan" / "link this plan to an issue" | `dev plan link <file>` to create a new issue from it (`--repo <owner/repo>` to create it in another repo), or `dev plan link <ref> <file>` to attach it to an existing issue in any repo |
| "create a plan / project brief / tech design for X" | `dev plan new "X"` — templated by default (brief sections + empty `## Tech design`), then edit the created file |
| "create a blank/freeform plan for X" | `dev plan new "X" --blank` — just the H1, no template |
| "file X under plan N" / "X depends on M" | `dev plan new "X" --parent N --blocked-by M` — a native sub-issue of N with a blocked-by edge to M at creation (`link` takes the same flags); refs are `n`, `repo#n` (under the `default_org` setting, else the target's owner), `owner/repo#n` or a URL. The template is prefilled: Background with N's anchors, Out with N's other children, Consumes with one `` `<name>` — M `` placeholder per M |
| "file X in repo R" / "this node belongs in ai-flow" | `dev plan new "X" --repo R [--parent N]` — the issue is created in R (`owner/repo`, or a bare `repo` under `default_org`) without leaving the checkout; a bare `--parent` is read in R. `link <file> --repo R` does the same from a draft. Never beside `--org`, which is `--repo <plans repo>` |
| "install / update the dev plan workflow stub" | `dev plan init` — writes `.github/workflows/dev-plan.yml`; review with `git diff`, then commit |
| "is this plan in sync?" | `dev plan status` |
| "build this plan" / "run the plan" / "build everything it waits on" | `dev plan build <ref>` — every node of the ref's subtree run as its blockers finish, a blocker outside it waiting in place; a leaf whose blocker has no PR — or a PR that conflicts or is red, no base to stack on; the built node's PR is a row under it, ⏳/💥/❌/✋ by its checks and mergeability — is refused naming it. `--reach` follows the blockers into other plans (the subtree plus what it waits on), each plan entered printed as a notice — nothing is ever asked; `--dry` shows what would run, `--json` streams events. Driving is claiming: on a plan nobody drives, `build <ref>` assigns the driving identity (`plan.driver`, else the `gh` login) to the ref and says so (``claimed plans#1 for `jp` — its driver until released``); a plan another identity drives is refused naming them; then the hold — and the `failed` a pass left — is lifted on that ref alone. One driver drives the whole tree: every leaf at any depth, a sub-plan derived from its nodes and never started. `--local` on a terminal is attended: the driver stays driving through a lull (nothing in flight, nothing ready — PRs to merge, a failure, a hold; the footer counts them) until a hand readies a node or every node is done, and ends on `q`, `stop` or the plan's end; off a terminal, under `--json` or dispatched, it ends at the lull with its tally |
| "split this plan into nodes" / "decompose the plan" / "apply the split" | `dev plan split <ref>` — the agent proposes the nodes and the proposal is staged in the plan's `## Subtasks` (one line per node under `<!-- dev-plan:subtasks staged -->`) with a draft plan file per new node beside the pulled plan; read and edit the drafts, run it again to re-stage from them, then `dev plan split <ref> --apply` creates the nodes as sub-issues with their edges and rewrites the section as the slug → issue map, holding an unheld plan first so the new nodes wait for a review — the one place a hold is set for you; `new` and `link` create an unheld plan (`plan.split_hold`). See *Remote lifecycle* below |
| "open the plan" / "show me the plan on the board" / "let me look at it before anything runs" | `dev plan open <ref>` — for a human at a terminal: a driver of the ref started paused and the board over it, every node and check finding drawn (a failure is a `✗` row, not a refusal), nothing dispatched and nothing claimed until `b` — opening is looking. On a plan nobody drives the footer reads `no driver — b claims and drives`; on a plan another identity drives the board is in observe mode (`observing — driver alice, nothing dispatched here`): every node drawn, `b` refused naming the owner, while `h`, `r`, `a` and `u` still write to the issues. The plan's root is the top row of the board, so `r` on it lifts the plan's hold and `r` on a node the node's own marks, `a` hands the row's issue to `d3mlabs-buildhost` and `u` releases its driving identity, the row reading what the readback derives as the key acts, the driver woken for a pass within a second (`f` wakes it alone); the driver dispatches to the pools as `build` does, or runs the nodes on this machine under `--local`; `--reach` opens what `build --reach` would drive. Before its first pass the driver pulls every node it reached into `.cursor/plans/` as pulled plan files and refreshes their `store:` blocks after every pass, so the plan is in the editor too. `q` with nothing in flight ends the driver and prints its tally; after `b` started a pass, `q` detaches as on any build. A ref whose driver already runs here re-attaches to its board. It needs a terminal and refuses off one — an agent does not run it: `dev plan graph <ref>` prints the same plan, and is what an agent reads |
| "pause this plan" / "don't build this yet" / "let it run again" / "retry that failed node" | `dev plan hold <ref>` / `dev plan resume <ref>` — the `held` label; a held plan holds every node under it and a build that reaches into it never lifts it. A pass that fails labels its node `failed` beside its ❌ comment; `resume` clears that too, resets the rework count on the node's open PR, and says which it did (`resumed dev#1207 — cleared failed`, `… — cleared failed and reset the rework count`) — the one exit from a hold, from a failure and from a spent rework cap; `build <ref> --local` on the node is the retry that also starts it. The board's `h` and `r` are the same writes (one service, `BoardActs`): on a node's row the node's marks, on the plan's root row — the top of its tree — the plan's hold |
| "what's building on this machine?" / "get back to that build" / "stop that build" | `dev plan watch` — this machine's builds (`build --local`'s and `build --watch`'s) newest first, running / finished / abandoned, each with its age and *next build removes it* on a finished or abandoned one older than the cache TTL (a starting local driver sweeps those, and the node locks nobody holds); `dev plan watch <ref>` (or a dispatch id from the listing) re-attaches the board of a `build --local`, `build --watch` or `open` whose watcher was left with `q` — the driver is its own process and builds on. The board is a view on the plan files the driver pulled (it reads nothing from GitHub): each plan the build follows is a foldable row at the top of its tree, its nodes under it; the title is the driver's `<status> · <dispatch id>`, the footer `driving`, the lull's counts or `paused — nothing dispatched until b`; `h` holds and `r` resumes the focused row's issue (the plan's hold on its root row), `a` hands it to `d3mlabs-buildhost` and `u` releases its driving identity, the row reading what the readback derives as the key acts; `x` on a built node whose PR row reads 💥 or ❌ — or on that PR row — asks the driver for a rework of the PR (below), the footer saying what it came to and the row following at the driver's next pass; `p` pauses the driver, `b` lifts the pause; every act wakes the driver for a pass within a second and `f` wakes it alone; `q` leaves the board again (with nothing in flight it ends the driver instead, as `stop` would, and prints its tally), and `dev plan stop <ref>` (or the id) ends the driver as Ctrl-C at its watcher would and prints its tally (a dispatched driver's naming the runs it leaves to GitHub under `continuing`); the driver's stream, its log and each pass's log and run record (`<n>.json` — what became of the pass, read by every driver and `graph` on the machine, so a failed pass still reads ❌ after a restart) sit under `$XDG_STATE_HOME/dev/plan-builds/<dispatch id>/` |
| "rebase that PR" / "the PR row reads 💥" / "that node's PR is red, have the driver fix it" | `dev plan rework <node>` — asks one `build-node --rework` pass on the node's 💥 conflicting or ❌ red PR: the `rework` label put on the node (as `hold` puts `held`) and read back, the last line `rework asked for dev#10 — the row follows at the driver's next pass` (or `already asked`, or the refusal — no open PR, a PR that is a base). No driver is looked for: the label waits on the node, and whichever driver next derives it — this machine's, a pool's — reads 🔁 `rework asked` and dispatches the pass, lifting the label as it does (one ask, one pass; two drivers converge). The board's `x` on the node's row or its PR row is the same act with the same words in the footer, the row reading 🔁 from the readback. At its next pass the driver runs the pass on the node's existing branch — dispatched to the pools as the App, or as a child under `--local`; rebased onto its base, conflicts handed to the agent, the repo's verbs, a push to the same PR; no new PR — and the row reads ⏳, then the PR's new standing. A PR 💥 alone (no check failed) whose rebase applied cleanly is pushed without the agent's turn — the comment reads `no agent turn`, the stamp `model:none` — and its CI judges the rebased tree; a ❌ PR gets the turn either way. The pass refuses a branch whose head commit is not dev's: a person took the PR, and it is theirs to finish. A label whose PR became a base or merged meanwhile is lifted undispatched by the next pass and said. Ask only when the driver will not take it itself: a local driver derives 🔁 `rework` on a built node whose 💥/❌ PR it last committed on (a pass's commit for its requester) and dispatches the pass on its own, up to the checkout's `plan: rework:` passes per PR (three unsaid), the count one comment on the PR; the cap spent, the row reads `rework cap spent — 3 of 3, PR still ❌ red` (`dev plan resume <node>` resets the count, `rework` asks one more pass), and a commit by a hand or another driver at the head reads `taken by \`login\`` — the PR is theirs |
| "the PR row reads 🧩" / "push the workflow change the pass left" / "why is this built node still blocking?" | `dev plan apply-workflows <pr>` — a dispatched pass cannot push `.github/workflows/**` as the App, so it lands the rest and leaves that diff as a patch in its comment under the `workflows-patch` label; the PR is no base for dependents until an operator pushes the patch with their own credentials (`--dry` prints it first); a PR merged with the label still on reads `merged with its workflow patch unapplied` and the workflow change needs a PR of its own |
| "address the open feedback on this plan" | see below |
| org-wide / cross-repo plan (not tied to this repo) | add `--org` to `new`/`link`/`pull`/`push` — the configured org plans repo: `--repo <plans repo>` on the creating verbs, "a bare number is the plans repo's" on the rest |

## Document stages: brief → tech design

A templated plan is one evolving document: brief sections (Problem /
Opportunity through Implementation plan — the "should we do this?" half)
followed by a `## Tech design` skeleton (the "how" half). An empty Tech
design section means the plan is at brief stage; acceptance (allocating
people/agents) means filling it in **in place**, deleting each section's
guidance text as the section is completed. A big project's brief may instead
link out to separate design plan issues by issue URL. Stage is advisory
only — nothing gates `/split` or `/build` on it.

The template is dev's: `dev plan new` scaffolds every templated plan from
the bundle the installed dev ships, in whichever repo the plan lands, and
reads nothing under a repo's `.github/ISSUE_TEMPLATE/`. The plan workflow
stub `.github/workflows/dev-plan.yml` is the one file `dev plan init`
writes, owned by its first line — `# carried from dev <version> — do not
hand-edit; run `dev plan init` to refresh`, the marker naming the package,
the version it was rendered from and the command that refreshes it: the
job a `dev plan build` driver dispatches this repo's nodes as. It is
dev's `share/workflows/dev-plan.yml` rendered under that line — a
repo-specific fact is an input or a `vars.*` read in the body, never an
edit to the copy; a copy without the marker is the repo's and `init`
leaves it alone.

## One template at every level: Scope's In, Out, Provides, Consumes

A node is a plan. A root plan, a sub-issue under it and a sub-plan fill the
same template; `### Scope` carries four fixed subsections — `#### In`,
`#### Out`, `#### Provides`, `#### Consumes` — that `dev plan graph --check`
and `dev plan build-node` read by name. A body carrying them is *templated*;
a body without them (a bug, a chore, a `--blank` plan, an issue filed from
the web) is *opaque*: it builds and orders by `blocked_by` edge, but nothing
can consume it by name — a Consumes entry naming an opaque issue fails the
check.

- **Provides** lists the contracts this plan exposes, one per line as
  `` `name` — what it is ``. An entry names something a consumer pins,
  calls, runs or reads at a release — a type, a flag, a verb, a target, a
  file schema, a behaviour, a release. The state of another document is
  never one: an edit to another plan is an `### Amends` entry (below). The
  backticked name is the identity the check matches, and it is the entry's
  *leading* code span followed by the dash — an entry that starts with prose
  or puts the code span further in has no name and fails the check naming
  the line; nothing is ever guessed from the text. For a root plan the list
  is its deliverables, and after a split each entry is realized by a child
  carrying the same name.
- **Consumes** lists what this plan takes from other issues, as
  `` `name` — <ref> ``, the same grammar. **A Consumes entry has a
  `blocked_by` edge to the issue it names**, and the name is a Provides
  entry of that issue; an edge without a Consumes entry is pure ordering and
  needs no entry. A plan that stands alone writes "Nothing".
- The freehand header lines (`Depends on: …`, `Follows …`, `Unblocks …`) are
  Consumes and Provides without a section; `Part of` stays, since the native
  parent link is the record.
- **A sibling is named by its ref**, wherever the body mentions it — an Out
  line, a Consumes entry, a design paragraph: `dev#1260`, `ai-flow#273`.
  Never by its place in a proposal, a tier or a table (`node 3`,
  `nodes 0–6`, `the tier 1 node`): that number means nothing once the
  issues exist, and a pass reading the body cannot follow it.

`### Amends` is the optional fifth fixed heading: one entry per edit this
plan made to another plan's body, `<plan> § <anchor> — <what changed> (done
<date>)`, made through `dev plan` when this plan is written.

## Multi-repo plans: the `Target repos:` line

When canonizing a plan whose work lands in other repos (especially
`dev plan link --org`), include a `Target repos: owner/a, owner/b` line near
the top of the plan body. It declares the plan's scope and narrows the repo
menu `dev plan split` routes sub-issues within (`dev plan new --org`
scaffolds the line; fill it in). Without it, every node routes to the
plan's own repo.

## Remote lifecycle (the GitHub-side commands)

Once canonical, the plan is driven from GitHub comments — `/ask` and `/edit`
refine the body — and from dev's verbs. Bare `dev plan split <ref>`
proposes the decomposition with the agent and stages it in the plan's
own `## Subtasks` section, pushed like any edit of the body: a
`<!-- dev-plan:subtasks staged -->` marker and one line per node —
`- <slug>: <title> — repo <owner/repo>`, its facts after dashes
(`manual`, `consumes <slugs and refs>`, `rewrites <ref> @ <updated_at>`);
`- <slug>: <ref> — <title>` for a node as it stands — with a draft plan
file per new node beside the pulled plan
(`.cursor/plans/split-gh-<n>-<slug>.plan.md`, an unlinked plan whose
header names its `slug:` and `plan:`; the section says what the drafts
say, never the other way). Review and edit the drafts, run the bare verb
again to re-stage from them, then `dev plan split <ref> --apply` creates
the nodes as sub-issues with their `blocked_by` edges, blockers first,
links each draft to its issue and rewrites the section as
`<!-- dev-plan:subtasks applied -->`, the map of slugs to issues — the
only record of which node a slug became; the children carry none. Before
the first node is created, `--apply` puts `held` on a plan whose root
lacks it and says so, so the new nodes wait for a review before a
driver starts them — `dev plan build <ref>` or `resume` lifts it;
`plan.split_hold: false` in dev's settings opts a deployment out. A re-run reconciles by slug — a retitled node is the same node, a
new slug a new node — and rewrites only a node resting on an anchor the
plan lost; a kept node whose proposal adds a Consumes entry gains the
entry and its edge, its prose untouched. A node never edits a plan body:
a decomposition needing one names the `### Amends` entry the author
makes first, and the split refuses until it carries *(done <date>)*.
`/build` builds a PR (or
iterates when commented on a PR), `/build --split` orchestrates the
sub-issues in dependency waves; `dev plan build <ref>` is the driver
behind `/build`: it runs every node of the ref's subtree as its blockers
finish (`--reach` to follow them into other plans) — each dispatched to
its repo's plan workflow and linked,
`--watch` to stay until the tally, re-deriving the plan every
`plan.watch_tick` seconds of dev's settings (`DEV_PLAN_WATCH_TICK`, the
user file, the system file; 30 unset — the machine's, never a checkout's
dev.yml) while something changes, up to eight ticks apart while nothing does, so a
PR merged or an issue closed by hand shows within a tick — the driver
then a process of its own, the command the board over its record, as
under `--local` — or `--local` to run them on this machine — and `dev plan build-node <plan> <node>`
is one node's pass run by the plan workflow (or the local driver) in a
git worktree of its own under the repo's `.git/dev/worktrees/<n>`, with
two ends: a PR on `ai/<n>-…` from the changes the agent left, or the
node closed as **completed** when the agent left none and ended its
final message on one line `Complete: <why the work already exists>` —
the reason recorded under the mark. A pass that leaves neither (the
work belonged in another repository, the agent could not do it or
stopped short) fails and the node stays open; a pass never closes a
node as not planned. One comment on the node, posted ⏳ and edited in
place into ✅ Built with the PR, ✅ Closed as completed, or ❌ (naming
the worktree a failed pass kept).
**The driver is the assignee.** A plan's driver is the driving identity
among its assignees — `d3mlabs-buildhost` when it is one of them, else
the first listed — inherited by every node under it that names none; a
plan nobody is assigned to is not driven. **Assign the build user to
drive a plan; assign yourself to drive it from your laptop**: `gh issue
edit <n> --add-assignee d3mlabs-buildhost` (or `a` on the board) hands
the plan to the org's relays, which drive as that identity; a plan
assigned to you is yours, and `dev plan build <ref>` or `open` on your
laptop drives it as your `gh` login (`plan.driver` when set) and
starts nothing another identity drives. `new` and `link` create the
plan unheld; the `held` label is the owner's pause and the split's
review gate, lifted by `dev plan build <ref>` or `dev plan resume
<ref>`. A
`## Subtasks` section still marked staged fails `graph --check` and
blocks `/build` until `split --apply` applies it or the section is
deleted; a section without the marker is prose and stages nothing. The
section round-trips through `dev plan pull`/`push` like any other body
content. Full reference:
[docs/commands.md](https://github.com/d3mlabs/ai-flow/blob/HEAD/docs/commands.md)
and
[docs/plan-lifecycle.md](https://github.com/d3mlabs/ai-flow/blob/HEAD/docs/plan-lifecycle.md)
in d3mlabs/ai-flow.

## A correction is an edit, not a comment

When analysis shows an issue's text is wrong or incomplete — a step that
names one issue where two are needed, a tripwire stated too narrowly, a
background sentence describing intended behavior as current, a missing
ordering between steps, a bug's "what to change" that misses a case — the
fix is an edit to the issue body through `dev plan` (pull, edit, push).
This holds for every issue, templated or not: `/build` and `dev plan
build-node` read the body — the node's, its blockers' Provides and PRs,
its ancestors' TL;DR and Key decisions — and the command's own text,
never the discussion, so a comment that says "step 0 should read X"
leaves the issue saying something else until someone transcribes it, and
the next build never sees it. `dev plan pull`
and `push` work on any issue, not only plans.

Comments are for what the issue's owner has to decide: a question, a
proposal that changes scope or a Key decision, feedback that argues with
the issue rather than correcting it. The "new or changed decision"
procedure below applies to those. Before posting a comment, ask which of
the two this is.

## Addressing open feedback

Open feedback lives as issue comments (often quote-anchored). To address it:

1. Read the plan file's `<!-- ai-flow … -->` header for the `issue:` reference
   (`owner/repo#n`).
2. Fetch the comments: `gh api repos/<owner>/<repo>/issues/<n>/comments --paginate`.
3. `dev plan pull <ref> --merge` first if the plan is behind.
4. Apply the quoted feedback to the local plan file (a quote anchors the
   section it concerns), then `dev plan push`.
5. Report which comments were addressed and which were skipped (and why).

## Link format (GitHub is the backend)

Plan links use GitHub URL format everywhere — the local plan file included,
since its **markdown body** becomes the issue body. Never use local filesystem
paths (`/Users/…`) in a plan.

- Files: `https://github.com/<owner>/<repo>/blob/HEAD/<path>` (`blob/HEAD`
  always points at the repo's default branch).
- Other plans: their issue URL (`https://github.com/<owner>/<repo>/issues/<n>`).
- A section of another plan: its issue URL with the heading's anchor,
  `https://github.com/<owner>/<repo>/issues/<n>#key-decisions`. Never a bare
  `#anchor`: on any other issue it resolves to that issue's own heading or to
  nothing. A node's `### Background` links its plan's TL;DR and Key decisions
  this way, and so does every link a node makes to a decision, the Rollout or
  Other considerations of its plan.
- When working locally, resolve a `blob/HEAD` link to the workspace checkout
  (`~/src/github.com/<owner>/<repo>/<path>`) and read the file there — do not
  fetch it from GitHub.
- If a plan contains a local path (e.g. from a cmd+L file reference), rewrite
  it to the formats above while editing.

## Layers of a linked local plan file

A linked `.plan.md` has up to three layers. Only the markdown body is
canonical on GitHub:

```
<!-- ai-flow
issue: owner/repo#n
synced_at: …
store:
  read_at: …
  title: …
  state: open
  state_reason: null
  labels: [held]
  assignees: []
  parent: owner/repo#m
  blocked_by: []
  sub_issues: [owner/repo#k]
  pull_request: null
  author: …
  updated_at: …
-->
---
name: …
overview: …
todos: […]
isProject: false
---

# Plan title

…markdown body…
```

| Layer | On disk | On GitHub | Owner |
|---|---|---|---|
| `<!-- ai-flow -->` header: `issue:`, `synced_at:` | yes | no | `dev plan` sync guard |
| `<!-- ai-flow -->` header: `store:` block | yes, once pulled | no | the store — written whole by every `dev plan pull` and, for every node a driver reached, by `dev plan open` / `build --local` before the first pass and after each pass; read by `Dev::Plan::LocalStore` |
| YAML frontmatter (`---`…`---`) | yes (optional) | **no** | Cursor plan UI |
| Markdown body | yes | **yes (canonical)** | humans + ai-flow review |

The `store:` block is what the store read of the issue — the facts a
`Node` is made of, the refs of its sub-issues, and `read_at`. A directory
of pulled files is a `Plan::Store` through it. Never edit it: the next
pull, or the next pass of a driver that reached the node, overwrites it
whole, whatever the body's state. A driver (`dev plan open <ref>`,
`build --local`) writes one file per node it reached before its first
pass and refreshes each after every pass — a body you edited is kept
with its `synced_at`, the header alone taken; a clean one follows the
issue as a pull would. Files a driver left and nobody edited are
removed after the cache TTL by the next driver's start.

Cursor YAML frontmatter (`name`, `overview`, `todos`, `isProject`) is local
editor state — a picker label and session checklist. **Do not hand-edit
frontmatter into issue-facing prose**, and do not expect `dev plan push` to
publish it. Sync compares and PATCHes the markdown body only; ticking a todo
or renaming in Cursor must not mark the plan dirty. Absence of frontmatter is
valid (e.g. a fresh `dev plan pull`); Cursor may add it the next time it opens
the file.

## Conventions (do not violate)

- Linked plan files start with an `<!-- ai-flow -->` HTML comment header
  carrying `issue:` and `synced_at:`, and — once pulled — the `store:`
  block. **Never hand-edit `synced_at`** — it is the sync guard's record of
  the remote state; never hand-edit `store:` either — it is the store's,
  and the next pull or driver pass overwrites it.
- **The body and title sync only through `dev plan`.** Never change a plan
  issue's body outside it (`gh issue edit --body`, the web editor): that
  bypasses the conflict guard and stales the merge base, which degrades
  future pulls from auto-merge to manual reconciliation. The title follows
  the local H1 on push, so a title changed on GitHub is overwritten next
  push. Metadata is not the body: milestone, labels, assignees and project
  fields are set with `gh issue edit` or on the board as usual, and the guard
  ignores them.
- A plan file without the header is a local draft; nothing syncs until it is
  linked (`dev plan link`). Ask before canonizing a scratch draft.
- If `dev plan push` refuses because the remote changed, run
  `dev plan pull <ref> --merge`, resolve any conflict markers in the file, then
  push again.
- If `dev plan push` reports nodes `changed by this push`, the edit reached
  sections those sub-issues were written against (their Background links,
  plus TL;DR and Key decisions, which every node gets): re-run `dev plan
  split` as the report says so their specs follow. If it refuses because a
  node is dispatched or running, wait for the pass or, when the edit must
  land now, `dev plan push --force` — the node's PR then carries a
  `parent-synced-at` stamp older than the body, so review it against the
  new text. Hold the plan first (`dev plan hold <n>`) to edit it freely
  while passes finish; a held plan is never refused.

## Issues a plan should own

Discovering work is normal, whether mid-deliverable or while analysing a
plan against the code. Every issue filed that a plan's text accounts for is
placed under that plan at creation — a native sub-issue (so the plan's
sub-issue list and `/build --split` see it), with its milestone set — and
the plan body says where it sits. An existing issue the plan turns out to
depend on is parented the same way. Which of three cases applies is read
from the plan's own text:

- **Absorbed** — it blocks a Provides entry of the plan, or trips one of its
  tripwires: a sub-issue under the plan, the plan's milestone, and its own
  Provides carrying the entry's name.
- **Deferred** — it needs a decision the plan reserved to itself, or a scope
  the plan lists as out: a later milestone, and an entry in the plan's Out
  list naming it.
- **Ask** — neither (new behaviour nobody asked for, blocking nothing): ask
  before filing. This is the only case that needs the human.

Order it when it is placed: a blocked-by edge from the new issue to each
issue it waits on (plan siblings or anything else, cross-repo included), and
a Consumes entry for each edge whose target it takes a named contract from.
The edges are the only record — `/build --split` and `dev plan graph` walk
them; prose ordering alone is drift.

Whatever the case, the turn's summary reports each issue filed: number,
parent, milestone, blocked by, the case, and the one-sentence reason —
placement is verified from that line without opening anything.

Which tool: the body, title, parent and edges go through `dev plan`
(`dev plan new --parent <ref> --blocked-by <ref>`; `dev plan link` takes the
same flags). Everything `gh` has a flag for — milestone, labels, assignees,
project fields — goes through `gh`. Parenting an issue that already exists
has no `dev plan` verb; it is one API call:
`gh api -X POST repos/<o>/<plans-repo>/issues/<n>/sub_issues -F sub_issue_id=<id>`,
where `<id>` is the child's `id` field (`gh api repos/<o>/<r>/issues/<m> --jq .id`),
not its number.

### A new or changed decision

A decision recorded in a plan's Key decisions can rework issues that were
planned under the old one. Before pushing it, walk the issues it reaches and
flag what it touches. The walk starts from:

- the plan itself: Scope (Provides, Consumes, Out), the implementation
  table, Related, sub-issue render;
- each ancestor's lines that name this plan or its theme, and the issues
  those lines point at;
- every issue that mentions the plan: the issue timeline's
  `cross-referenced` events (`gh api repos/<o>/<r>/issues/<n>/timeline`)
  list them in one call.

Each issue reached is opened and read before it is judged; a title rarely
says whether the body uses the decision's concepts. The passages that use
them — a paragraph, a table row, a list item — are what the decision
affects; an issue with none is a leaf and nothing is collected from it.

A link is followed only from a passage the decision changes, never from
the rest of the issue, so a hub contributes the one row about this theme
and not its forty other links. Closed issues are read, never expanded.
Inbound references (the timeline query, on that issue) are walked only
for an issue the decision closes or re-scopes, since those make every
pointer at it stale; a note added invalidates nothing. The walk ends when
no passage adds an unvisited open issue. It is bounded by where the prose
stops using the decision's concepts, not by a hop count.

The set is the floor, not the method: anything the conversation shows is
affected is flagged whether or not a link reaches it.

The output is a list — issue, what changes (re-scope, a new edge, close, a
note) — and it is an ask, since it reworks scope the human set. A miss
("you forgot #n") is answered by adding the link that would have put #n in
the set (an ancestor dependency line, a Related entry), so the next decision
in the area is bounded by construction.

The walk ends by making the edits it produced and writing them down: each
edit to another plan's body goes through that plan's `pull`/`push` now, and
the plan carrying the decision records it under `### Amends` as
`<plan> § <anchor> — <what changed> (done <date>)`. An amendment is never a
node of the plan: a plan's body is read by every node of that plan when it
is dispatched, so whatever writes the body has to precede them all, and
only authoring does — a node for it would be a sink nothing in its own plan
consumes and nothing in the amended plan is edged to, valid by every
structural check and unordered against its real readers. `graph --check`
refuses an `### Amends` entry without its *(done)* mark.

Reading produces links: an issue used as context for a decision is linked
from the plan (Related) or by a one-line cross-reference comment on it.
Context that is only in the conversation is already drifted; the link is its
serialized form, and the timeline picks it up next time.
