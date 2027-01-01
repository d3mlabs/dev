# Agents: plans, skills, learnings, agent runs

dev carries four agent-facing features: plans as GitHub issues, skill
distribution, org learnings, and `dev agent run` — dev's own client for
running a coding agent over the Agent Client Protocol. All work without
a `dev.yml`.

## dev plan

The GitHub issue is the canonical plan; the local
`.cursor/plans/gh-<n>-<slug>.plan.md` is a working copy with an
`<!-- ai-flow … -->` header linking the two. The header's `synced_at`
names the sync point, and `pull`, `push` and `status` judge the copy
against the issue body as it was at that point, kept under
`$XDG_STATE_HOME/ai-flow/`. Under `synced_at`, `pull` writes a `store:`
block — what the store read of the issue: `read_at`, `title`, `state`
and `state_reason`, `labels`, `assignees`, `parent`, `blocked_by`,
`sub_issues` (refs), `pull_request` (url, state, merged, mergeable,
checks, labels; `null` without one), `author`, `updated_at` — the facts
a `Node` is made of, so a directory of pulled files reads as a
`Plan::Store` through `Dev::Plan::LocalStore` (the graph `GitHubStore`
reads for the same facts). The block is written whole on every pull
and by every driver on this machine after each of its passes, for every
node it reached (*The plan's files* under [Driving a
plan](#driving-a-plan)), and never sent; a hand edit to it does not
survive the next write, and a file `new` or `link` wrote carries none
until one. Every write of a plan
file lands whole (written beside, renamed into place), so a reader in
another process never sees a half-written file. Two checkouts on one machine holding the
same plan each judge from their own sync point: a push from one leaves
the other reading *behind*, and a push from the other is refused until
it pulls. A sync point's record is kept for the cache TTL (seven days)
after a newer one is written for the issue. A file whose record is gone
is never overwritten: `pull` takes the issue's body only when the file
already matches it, `pull --merge` keeps the file's body as a copy
ahead of the issue for `push` to publish, and without `--merge` the
pull refuses, naming both.

| Verb | What it does |
|---|---|
| `dev plan new "<title>" [--blank] [--org \| --repo <owner/repo>] [--parent <ref>] [--blocked-by <ref>]...` | Create an issue and a linked plan — in this repo, the org plans repo (`--org`), or the repo `--repo` names (`owner/repo`, or a bare `repo` under `default_org`): a node of a plan whose work lands elsewhere, filed from this checkout. Templated from dev's bundled tech-design template, whichever repo it lands in; `--blank` scaffolds only the title. `--parent` makes it a native sub-issue of that plan and prefills Background with the parent's anchors and Out with its other children; each `--blocked-by` adds a blocked-by edge and a Consumes placeholder. The plan is created unheld and unassigned: nobody drives it until it is assigned. |
| `dev plan link <ref> [<file>]` / `link <file> [--org \| --repo <owner/repo>]` `[--parent <ref>] [--blocked-by <ref>]...` | Attach a draft to an existing issue in any repo, or create an issue from it where `new` would; placed the same way, and unheld the same way. `--repo` beside a ref is refused: the ref names its repo. |
| `dev plan pull <ref> [--merge] [--org]` | Fetch the issue body; 3-way merge when both sides changed. Any ref form: `pull ai-flow#268` from a dev checkout writes `gh-ai-flow-268-<slug>.plan.md` with `issue: d3mlabs/ai-flow#268` in its header — the file is named by the ref's repo, so one number in two repos never collides. A split plan's native sub-issues (open/closed, assignee, blocked-by) are rendered under the body as a read-only section, refreshed on every pull, and the header's `store:` block is written whole from what the store read (see above). |
| `dev plan push [<file>\|<ref>] [--org] [--force]` | Update the issue body. A ref finds the linked plan by its repo and number (`push 268` with only ai-flow#268 pulled is refused naming `d3mlabs/dev#268`, the ref to pull first). Refuses to overwrite newer remote edits. Never sends the sub-issues section. A plan with nodes pushes through the drift report: the nodes whose linked sections changed are listed, and the push refuses while one of them is dispatched or running unless `--force` (see [Drift](#drift)). After the update, the `blocked_by` edges the body's Consumes entries name and the issue lacks are written, then `graph --check` runs over the pushed issue's reach and each failure prints as a notice; the push never refuses on one. |
| `dev plan status` | clean / ahead / behind / diverged, per linked plan. |
| `dev plan graph <ref> [--reach] [--deep] [--check] [--json]` / `graph --org […]` | The plan printed — what an agent, a script or a pipe reads, where `open` draws: the plan's DAG read off GitHub, every node of the ref's subtree in topological order with its derived state, its driver in the column beside it (`<login>`, or `—` for none), blockers and links, the ready set, the check findings; `--reach` adds what the subtree waits on, across plans. See [The graph](#the-graph). |
| `dev plan open <ref> [--reach] [--local]` | The plan on the terminal — the front door to [the board](#the-board): a driver of the ref started paused and the board over it, every node and finding drawn, nothing dispatched and nothing claimed until `b`, the ref's hold kept. A plan nobody drives says `b` claims it; a plan another identity drives opens in observe mode, drawn and never driven from here. The driver dispatches to the pools as `build` does, or runs the nodes here under `--local`; either way it pulls every node it reached into `.cursor/plans/` before its first pass and refreshes those files after every pass. `q` with nothing in flight ends the driver; with a pass in flight it detaches. Needs a terminal; off one, refuses naming `graph`. See [Opening a plan](#opening-a-plan). |
| `dev plan split <ref> [--apply] [--model <id>]` | Decompose a plan into the nodes that build it: the agent proposes, the proposal is staged in the plan's `## Subtasks` section (one line per node) with a draft plan file per node beside the pulled plan, the staged plan is judged by `graph --check`, and `--apply` creates the nodes as sub-issues with their `blocked_by` edges, blockers first, rewriting the section as the map of slugs to issues. See [Splitting a plan](#splitting-a-plan). |
| `dev plan build <ref> [--reach] [--dry] [--local [--jobs N]] [--watch] [--model <id>] [--json]` | Drive a plan as one identity: every leaf of the ref's subtree, at any depth, run as its blockers finish — `--reach` follows the blockers into other plans — each as a `build-node` pass dispatched to its repo's plan workflow (`--local`: run in its checkout on this machine); a sub-plan is derived from its nodes and never started. Claims the ref first when nobody drives it, refuses it when another identity does, then lifts its hold; starts only the leaves it drives. Under `--watch` or `--local` the driver is a process of its own that `q` leaves building while a pass is in flight (and ends, as `stop` would, when nothing is) and Ctrl-C stops; on a terminal the local driver stays driving through a lull until the plan is complete. See [Driving a plan](#driving-a-plan). |
| `dev plan build-node <plan> <node> [--model <id>] [--local] [--rework]` | One node's agent pass in this checkout: the brief from the plan, one `dev agent run`, and one of two ends — a PR on `ai/<n>-…`, or the node closed as completed under the agent's `Complete:` reason; a pass that leaves neither fails. Under a job the pass reads its driver and its requester off the dispatch (`DEV_PLAN_DISPATCH_DRIVER`, `DEV_PLAN_REQUESTER`) and names both in the node's mark. `--rework` is the pass on the node's existing PR branch, rebased onto its base, under a job or `--local` alike. See [Building a node](#building-a-node). |
| `dev plan watch [<ref> \| <dispatch id>]` | This machine's builds — `build --local`'s and `build --watch`'s: the listing, newest first (a running build whose driver is paused listed as `paused`), or the board of one — the newest build of a ref, or a build by its dispatch id — re-attached from the record its driver writes; `q` leaves the board — the driver building while a pass is in flight, ended when nothing is. See [The board](#the-board). |
| `dev plan stop <ref> \| <dispatch id>` | Stop a detached build — the newest build of a ref, or a build by its dispatch id — as Ctrl-C at its watcher would: the driver ends its passes (a dispatched driver leaves its runs to GitHub) and writes its tally, which is printed. A build whose driver is not running is refused. See [The board](#the-board). |
| `dev plan hold <ref>` / `dev plan resume <ref>` | Put the `held` label on an issue / take `held` and `failed` off it, saying which. A held node never runs; a held plan holds every node under it; a node whose pass failed carries `failed` until `resume` clears it. The hold is the owner's pause and the split's review gate (`split --apply` holds an unheld plan before its first node); `new` and `link` set none — an unassigned plan is not driven, so there is nothing to park. `build <ref>` lifts both marks on its ref alone. |
| `dev plan rework <node>` | Put the `rework` label on a node whose PR is 💥 conflicting or ❌ red — the hand's ask for one more `build-node --rework` pass, whatever the cap or who last committed — and read it back; refused for a node with no open PR or a PR that is a base. No driver is looked for: the label waits on the node until one's pass dispatches the rework and lifts it. See [A conflicting or red PR](#driving-a-plan). |
| `dev plan apply-workflows <pr> [--dry]` | Push the workflow patch a dispatched pass withheld — the changes under `.github/workflows/**` it could not push as the App — onto the PR's head with your credentials, and lift the `workflows-patch` label; `<pr>` is `owner/repo#n`, `repo#n`, `n` or the PR's URL. `--dry` prints the patch and the files it touches. See [The workflow patch](#the-workflow-patch). |
| `dev plan init` | Write or refresh the plan workflow stub at `.github/workflows/dev-plan.yml` (see [The plan workflow stub](#the-plan-workflow-stub)). Only a file still carrying dev's marker comment is overwritten; drop the marker to own it. Review with `git diff`, then commit. |

`--org` targets the org plans repo (the `plans_repo` setting) instead of
the current repo. It is sugar: on `new` and `link <file>` it is
`--repo <plans repo>`, and the two together are refused as one choice;
on `pull`, `push` and `link <ref>` it makes a bare number the plans
repo's — every other ref form names its own repo, and those verbs take
no `--repo`.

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
the edited file is a linked plan. Once a plan is an issue, `dev plan
split` decomposes it and `dev plan build` drives it (below); the
comment-driven verbs — `/ask`, `/edit`, `/build` — are ai-flow's side:
[plan-lifecycle.md](https://github.com/d3mlabs/ai-flow/blob/HEAD/docs/plan-lifecycle.md).

### Drift

A node's Background links the sections of its plan it was written
against (`…/issues/<n>#tldr`, `#key-decisions`, `#decision-…`), and
`build-node` hands every node the plan's TL;DR and Key decisions whether
or not its body spells the links. Editing one of those sections and
pushing leaves the nodes' specs — and a running pass's brief — behind
the body. So `push` of a plan with sub-issues diffs every section, by
its GitHub anchor and with the subsections under it, between the body
on GitHub (the one the nodes were written against) and the body being
pushed, and reports each open node that links a changed anchor, with
its state and the anchors:

```
ℹ demo#2 (running) links #key-decisions, #decision-one-store — changed by this push
ℹ demo#3 (ready) links #key-decisions — changed by this push
ℹ re-run `dev plan split d3mlabs/demo#1` to bring the affected nodes' specs along.
```

A section no node links — Open questions, say — reports nothing, and
nothing is read off GitHub unless an anchored section changed. The
states are the graph's, the nodes' runs read off the plan workflow's
listing in each node's repo (a repo without the stub has none).

A node whose run is `queued` or `in_progress` read the previous body
and will open its PR against it, so the push refuses naming it:
`demo#2 is dispatched or running against the previous body — wait for
the pass, or push with --force`. `--force` pushes anyway and the report
says the node built against the previous body; the PR's
`parent-synced-at` stamp (see [Building a node](#building-a-node)) names
which. A plan carrying the `held` label pushes without the refusal
whatever its nodes show: the hold keeps the driver from dispatching
more, and `dev plan hold` then edit then `resume` is how an author
reworks a plan deliberately while passes finish. Once the run completed,
the push reports without refusing.

After the update, `push` writes the `blocked_by` edges the body's
Consumes entries name and the issue lacks — the edge rides the entry,
so the entry is where it is declared — and the result line names them
(`— blocked by d3mlabs/dev#1208`). An entry with no leading name gets
no edge: it is the failure below. Then `push` runs `graph --check` over
the pushed issue's reach — read off GitHub, so it judges the body every
node will read — and prints each failure in the check's words, then the
count:

```
✗ failure: demo#1 Consumes entry "the port — dev#1" names no contract — write it as `name` — <ref>
! d3mlabs/demo#1: 1 check failure — the plan does not build until fixed
```

The push stands whatever the check says; a failure is the author's to
fix at the edit that made it red, not at the next build. A clean body
prints nothing after the pushed line.

### The plan workflow stub

`.github/workflows/dev-plan.yml` is the job a `dev plan build` driver
dispatches on the repo, once per leaf of a plan that lands here, at any
depth — one driver drives the whole tree, and a sub-plan is derived,
never started. The stub is dev's
`share/workflows/dev-plan.yml` verbatim, as the lifecycle stub is: the
`workflow_dispatch` inputs, `run-name`, `concurrency`, read-only
`permissions`, and one job `uses:
d3mlabs/dev/.github/workflows/dev-plan-body.yml@v0` forwarding the inputs
and the adopter's ai-flow secrets (`AI_FLOW_APP_ID`,
`AI_FLOW_APP_PRIVATE_KEY`). The body runs on the self-hosted runners
carrying the `runner` label. dev is an adopter too: its own
`.github/workflows/dev-plan.yml` is the stub `dev plan init` wrote, which
is why the body is not at the stub's path as the lifecycle body is.

Inputs (`Dev::Plan::DispatchWorkflow`, all ten of GitHub's ten — the
next input retires one first): `plan` and `node` as `owner/repo#n` (both
required: a sub-plan is never dispatched, plans#139; a stub from before
it still sends an empty `node`, which the body runs one release under a
`::warning::` before refusing it), `bases` (the node's dependencies' PR
heads, comma-separated), `requester` (the logins the build is for,
comma-separated — the node's human assignees, else its plan's, else the
ticking event's sender, else the driver; requested as reviewers on the
PR, a machine user never, and named on the node's start comment),
`driver` (the GitHub login the driver drives as — `plan.driver`, or the
token's login on a laptop — recorded in the start comment beside the
requester; required, so a stub from before the input is refused by the
verb naming `dev plan init`), `id` (the dispatch id the driver minted),
`model` (passed through from `--model`), `driver_run` (the driver's run
URL, empty from a laptop), `runner`, and `rework` — `true` for a rework
of the node's PR (*A conflicting or red PR*, below), which the body runs
as `build-node --rework` and for which the node's open PR is the input,
not a sign of work underway. The body hands the verb every input but
`runner` on the environment as `DEV_PLAN_*` (`DEV_PLAN_DISPATCH_ID` for
`id`, `DEV_PLAN_DISPATCH_DRIVER` for `driver` — apart from
`DEV_PLAN_DRIVER`, which is the machine's own `plan.driver`). A build
dispatch never sends `rework`, so a stub from before the input keeps
building; a rework dispatched to one is GitHub's refusal naming the
input, and `dev plan init` there refreshes the stub.

`workflow_dispatch` returns no run id, so the run is named from the
inputs and the driver finds it by that name (`Dev::Plan::Dispatch#run_name`
computes the same string): `plan build-node <plan> <node> <id>`. The
driver lists the node's runs under that name *before* it dispatches: one
in flight is the node's run, and nothing starts — two relays of one
identity converge on one pass. Two concurrency groups stand behind that
read, keyed on the two things a driver works on. `plan-node-<node>`
(`Dispatch#concurrency_group`), the stub's, `cancel-in-progress: false`:
GitHub queues a second dispatch of one node behind the first, and the
job's first step after setup exits *already underway* — no mark, the
driver watches the other run — when an open PR on `ai/<n>-…` or an
earlier in-progress run of the same name exists; the backstop for the
window between a dispatch and its listing. `plan-tick-<plan>` is the
group a job that runs a driver's pass of the plan declares — one job per
tick, in the relay's own workflow — so two ticks of one plan queue and
never dispatch inside one another's window; it is not this job's group,
since a node's pass is not a tick and the group on it would run a plan's
leaves one at a time. On a machine, the same serialisation is the plan's
tick lock (*The executor*, below).

Two identities, as in the lifecycle workflow: the job's own token reads
(checkout, the PR and run listings) and writes nowhere; the identity step
mints the App token from the adopter's secrets and hands the verb step
alone `GH_TOKEN`. dev never holds the key. The App is the pass's
*writer* — the PR's author is `ai-flow[bot]`, every mark is its — and
never its driver: the driver is the `driver` input's login, and
`@d3mlabs-buildhost`, the org's build user, drives and never writes. A
pass under either writer may not push `.github/workflows/**` (*The
workflow patch*, below): a workflow a pass wrote would run on its
branch's next push with the repo's secrets, before any review. A
dispatch creates no branch:
the stub runs on the default branch and `dev plan build-node` fetches its
bases.

### The graph

A plan is a DAG GitHub already holds: its sub-issues are the nodes, their
`blocked_by` edges the order. `dev plan graph <ref>` reads it on every
call and derives each node's state from GitHub alone — how the issue was
closed, its PR, its labels, its edges — so there is no state file and a
restarted driver sees the same graph.

```bash
dev plan graph 106                    # a plan: its sub-plans as nodes, each state derived from its own nodes
dev plan graph 106 --deep             # every leaf under every sub-plan, each sub-plan checked too
dev plan graph ai-flow#253            # a leaf: itself, waiting on whatever it waits on
dev plan graph ai-flow#253 --reach    # the leaf plus everything it waits on, across plans
dev plan graph 104 --check            # the validity rules; non-zero on any failure
dev plan graph 106 --json | jq .ready # the snapshot, for a driver or a dashboard
dev plan graph --org                  # every open plan of the org plans repo as a node
```

What `<ref>` shows is its **subtree** — what a bare `build <ref>` drives
— with a blocker outside it waiting in place; `--reach` shows the
**reach**: the subtree plus, transitively, every node its nodes are
blocked by, in whatever plan — what `build --reach` drives. One row per
node, in topological order — the state's glyph and word, the node's
driver in a column of its own (the login, or `—` for a node nobody
drives; *The driver*, under *Driving a plan*), the ref, the title, the
PR or run link; what explains the state (what blocks the node, what
holds it) is a line of its own under the row, at the title column
behind `↳`, so a long title never pushes it off the edge:

```
🟢 ready       d3mlabs-buildhost  ai-flow#252  Executor port (plans#105)
⛔ blocked     d3mlabs-buildhost  ai-flow#253  Drive
                                               ↳ blocked by ai-flow#231 (ready), ai-flow#252 (ready)
```

The state is the node's own fact and reads the same whoever looks: a
ready leaf is `ready` for its driver, whoever that is, and the driver
column says who. `graph` drives as nobody and starts nothing, so it
applies no driver rule; a `build` driver starts the ready leaves whose
driver is its identity and reports the rest.

The glyph is the state's, not the surface's: `Plan::State#glyph` is the
one mapping, the terminal prints it, and the `--json` rows and the
`build --json` stream carry it as `glyph` beside `state`, so a panel or a
dashboard prints what it is handed and keeps no table of its own. A node
outside the subtree is labelled with its plan —
`ai-flow#252  Executor port (plans#105)`. A row wider than the terminal
wraps at the terminal's width with a hanging indent at the title column
— the glyph and the ref once per row — and a link is never cut: one that
would not fit moves whole to its own continuation line (the `ready:`
line and a check finding hang under their own prefix); a reason line
wraps under its own words, the `↳` once. `--json` rows never wrap.
Columns are measured in terminal cells. Terminals disagree on how far
they advance over a glyph made an emoji by a variation selector (⏸️,
🛠️, ⚠️): before drawing, `graph`, `build` and `watch` write one such
glyph and read the column back from the terminal, and the columns that
follow are set by its answer, so every row lines up whichever terminal
it is drawn in. Off a terminal nothing is asked.
The selection narrows what is shown, not what is read: bare, the
external blocker is still loaded, and the node waiting on it reads
`blocked by ai-flow#252 (ready)`. A sub-plan (an issue with sub-issues)
is one node of its parent, its state derived from its own nodes;
`--deep` lists its nodes under it instead. `--org` roots the graph at
every open plan of the org plans repo and takes no ref.

| State | Glyph | Derived from |
|---|---|---|
| `done` | ✅ | closed as completed — by a person, or by a pass whose agent stated the work already exists (its `Complete:` line, under the ➖ comment) — or its PR merged; a sub-plan: every node done or no_changes |
| `no_changes` | ➖ | closed as not planned, by a person; a pass never closes a node this way (a pass that changed nothing and stated no completion fails instead) |
| `built` | 🛠️ | an open PR on its `ai/<n>-…` branch |
| `running` / `queued` | ⏳ / 🕒 | its run is in progress / accepted and waiting — the executor's fact |
| `held` | ⏸️ | the `held` label on the node, or on its plan's root (*held by its plan*) — set by `hold` and by `split --apply` on an unheld plan, lifted by `resume` or by `build` on its own ref; the owner's pause and the split's review gate, never a statement of who drives |
| `failed` | ❌ | the `failed` label on the node — set by its pass beside the ❌ comment, lifted by `resume` or by `build` on its own ref, taken off by the next pass at its ⏳; under the label, a latest run that failed without exiting — killed, or gone with its driver — or a failed run on GitHub, which says nothing of how its pass ended: the executor's fact, for a pass that could not write the label. A local pass that exited is judged by its label alone, so a node `resume` lifted runs again whatever its last record says |
| `busy` | 🔒 | its latest run exited 75 (`EX_TEMPFAIL`) — the executor's fact |
| `unmarked` | ⌛ | a leaf whose latest run succeeded and whose mark — the PR or the completed closure its pass left — the store has yet to show; the row says so (*its pass succeeded — the PR or completed closure it left is not yet read*), and the driver does not start it again in the gap. The executor's fact, for a leaf alone: a sub-plan has no run, and is derived from its nodes |
| `blocked` | ⛔ | a blocker that is none of done, no_changes, built on a PR that can merge; each named with why |
| `manual` | ✋ | the `manual` label (set by `split --apply` on a `manual` entry of the plan's `## Subtasks`, or by hand), nothing left to wait for |
| `placeholder` | ⚠️ | open and unblocked, in a repo this machine has no checkout of — the executor's fact; `dev plan build` alone derives it |
| `rework` | 🔁 | built, its PR 💥 `conflicting` or ❌ `red`, the last commit on its branch a pass of this driver's, and the passes spent on the PR under the checkout's `plan: rework:` cap (three unsaid) — a local `dev plan build` derives it and dispatches it as it does a `ready` node; a sub-plan with a `rework` node reads `rework` |
| `ready` | 🟢 | open, unblocked, nothing dispatched: ready for its driver, whoever that is — the same on `graph`, the board and the stream, the driver column beside it saying who. A sub-plan is `ready` while any leaf under it is. A `build` driver starts the ready leaves whose driver is its identity; one another identity drives — or nobody does — is reported and never started here |

A blocker that is `built` is a base, not a wait, when its PR can merge:
its dependent stacks on the open PR. The PR's standing is read with the
PR — GitHub's `mergeable` and the check rollup on its head commit — and
a PR that conflicts or whose checks failed is no base: the dependent
reads `blocked by dev#10 (built, PR conflicting — <pr url>)` and the
PR is a row under the blocker, never a state of the node. The blocker
derives 🔁 `rework` and is dispatched again by the local driver that
builds it, under a cap per PR, while the PR is the driver's own; past
the cap, or once a hand has committed on the branch, it stays `built`
until a hand asks for a rework of it — the `rework` label on the node,
put there by `x` on its row at the board or by `dev plan rework <node>`
(*A conflicting or red PR* under *Driving a plan*, below). A PR
GitHub has not finished judging (`mergeable` unknown, checks running) is
a wait, not a base yet; a commit with no checks at all counts as green.
A PR carrying the `workflows-patch` label is no base whatever its checks
say: part of its pass waits in a comment for an operator's push, and the
dependent reads `blocked by dev#10 (built, PR workflow patch awaits an
operator push — <pr url>)` until `dev plan apply-workflows` lands it
(see [The workflow patch](#the-workflow-patch)). A node whose PR merged
with the label still on is `done` — its dependents build — and its row
says `merged with its workflow patch unapplied`.
A built sub-plan is a base through every node's PR. `held` and `busy`
are distinct — a label a human set, and a
run's own exit status (a pass works in a worktree of its own since
dev#1143 and no longer takes that exit for a held checkout; the state
stays in the stream's schema). Runs are
the executor's facts: `dev plan build` reads them off its `Plan::Executor`
and derives `running`, `queued`, `busy`, `unmarked` and `placeholder` from them, and
`failed` from a run whose pass left no label; `dev plan graph` asks no
executor, shows no run, and never derives those states — `failed` it
reads from the label alone.

`--check` applies the validity rules to the ref's plan (each sub-plan
too under `--deep`, every open plan under `--org`), reporting each
finding and ending non-zero on any failure. Failures: a staged
`## Subtasks` section (`<!-- dev-plan:subtasks staged -->`) not yet
applied — the marker is the one grammar of a stage, and a section
without it is prose; a `blocked_by` cycle; a Consumes
entry with no matching Provides on a `blocked_by` target, or naming an
opaque issue; a templated node with an empty goal, Success criteria or
Provides; a manual node naming neither a command nor an observable end
state; a root Provides entry no child realizes; a sink (a node no
sibling waits on) whose Provides realizes no root entry — a node closed
as not planned is out of both rules, realizing nothing; a child routed
outside `Target repos:`; a `Target repos:` entry naming a repo the plan
does not live in with no child there — work the driver cannot dispatch,
*split it first*; an `### Amends` entry without its *(done <date>)*
mark; an issue the caller cannot read. Notices: an opaque node; a node
whose title or In reads as editing a plan body; a templated leaf with
several Provides entries and a human step in its Rollout; a manual node
with no assignee; an edge to an issue outside the plan's subtree (a node
of a sub-plan beneath it is within); an edge no Consumes entry rides, on
a node that names its other waits (a node with no Consumes entry waits
by edge on purpose); a node closed as completed with no PR.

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
      "plan": "d3mlabs/plans#105", "state": "ready", "glyph": "🟢", "reason": null, "depth": 0,
      "manual": false, "templated": true, "sub_plan": false, "external": true,
      "blocked_by": [], "pr": null, "run": null, "assignees": [],
      "driver": "d3mlabs-buildhost", "requester": ["alice"] }
  ],
  "ready": ["d3mlabs/ai-flow#252"],
  "critical_path": ["d3mlabs/ai-flow#231", "d3mlabs/ai-flow#253"],
  "checks": [{ "level": "notice", "ref": "d3mlabs/ai-flow#253", "message": "…" }]
}
```

`glyph` is the state's, from the table above; `depth` is the longest
blocker chain under the node, for ordering; `critical_path` the longest
chain among the shown nodes; `external` marks a node outside the ref's
subtree; `driver` is the login that drives the node (null for none) and
`requester` the logins a pass of it is for — the node's human assignees
less its driver, else its plan's up the ancestors, else the driver; null
when nothing names one (*Three roles on a pass*, under *Driving a
plan*). The code is `Dev::Plan`: `Plan`,
`Node`, `Edge`, `State`, `Reach`, the derivation and the `Plan::Store`
port form a core that requires only itself and the standard library;
`GitHubStore` (one GraphQL query per plan through `gh api graphql`) is
its first adapter. The write side is the `Plan::Issues` port — every
body, label, comment, closure and sub-issue or blocked-by edge a verb
writes to an issue, and the readbacks those writes stand on — with
`GithubIssues` (the REST endpoints through `gh api`) as its adapter;
`Accessor` holds the port, names the adapter once as its default, and a
test stands a fake behind it.

### Splitting a plan

```
dev plan split <ref> [--apply] [--model <id>]
```

A plan is built node by node, and a node is a plan: the same template,
one PR's worth of work in one repo. `split` writes that decomposition.
The agent reads the plan's body and its existing nodes and proposes the
nodes as facts — a slug, title, repo, goal, success criteria, In, Out,
Provides, Consumes, whether a human does it — and dev renders each as a
templated body: `## Problem / Opportunity`, `## Success criteria`, a
`### Background` linking the plan's TL;DR and Key decisions by anchor,
and the four `### Scope` subsections. A dependency is a Consumes entry
naming a Provides entry of the node it waits on; there is no other way
to order nodes, so the edges and the Consumes can never disagree.

The stage is the plan's own `## Subtasks` section, written through
`pull`/`push` like any edit of the body, so it travels with the plan
and a clone sees it. A bare `split` pulls the plan, proposes, and
writes the section as a marker and one line per node:

```
## Subtasks
<!-- dev-plan:subtasks staged -->
- base: The base — repo d3mlabs/dev
- dependent: The dependent — repo d3mlabs/dev — manual — consumes base, plans#104
- kept: d3mlabs/dev#10 — A node as it stands
```

A line `- <slug>: <title> — repo <owner/repo>` is a node the apply
creates; its further dash-separated facts are `manual`, `consumes`
(the slugs and refs its Consumes name) and, for a rewrite of an
existing node, `rewrites <owner/repo#m> @ <updated_at>`. A line
`- <slug>: <owner/repo#m> — <title>` is a node as it stands. Nothing in
the section is prose, and the children carry no identity: the slug is
the plan's name for the node, and the section is the only map. Each
entry to create is rendered as a draft plan file beside the pulled
plan, `.cursor/plans/split-gh-<n>-<slug>.plan.md`, an unlinked plan
whose header names its `slug:` and `plan:` and whose body is the
node's as the issue will carry it (`Model:` kept, since `build-node`
reads it from the issue); `link` never resolves a draft as the sole
unlinked plan. A sibling has no number yet, so a draft names it by its
slug in the plan's repo, `owner/repo#base`, in Consumes and in Out; the
apply resolves every token to the ref it created. Edit a draft's body
freely and run `split <ref>` again: the section is rewritten from the
files — title and Consumes re-read from each draft — and no proposal is
asked for a slug that has a draft. Before anything is staged the plan
as it would stand — the real root with the section applied, its nodes as
the drafts leave them — is written as pulled plan files into a directory
of its own and run through `graph --check` over `LocalStore`, each
finding naming a staged node by its slug; a failure stages nothing.

`split <ref> --apply` creates the nodes from the section, blockers
first, by `link`'s machinery — the issue through the `Plan::Issues`
port, the draft linked to it as `gh-<m>-<slug>.plan.md` at the
conventional path, the sub-issue edge to the plan, one `blocked_by`
edge per Consumes target; a `manual` entry gets the `manual` label and
the plan's `Champion:` as assignee (a plan naming no champion cannot
carry a manual node). The section is then rewritten as
`<!-- dev-plan:subtasks applied -->` with `- <slug>: owner/repo#m —
<title>` per node and pushed, the native sub-issue list is put in
topological order through GitHub's priority endpoint, so the issue page
reads as `graph` does, and the plan is checked once more. The nodes are
not held: the plan's hold covers them until `build <ref>` lifts it. A
new plan carries that hold from `new` or `link`; a plan built at least
once does not, and a driver ticking on it would dispatch a node the
moment it exists — so before the first node is created, `--apply` puts
`held` on a plan whose root lacks it and says so (`held <ref> — its new
nodes wait for review; build <ref> lifts it`); a held plan is left as
it stands. `plan.split_hold` in dev's settings (`DEV_PLAN_SPLIT_HOLD`,
the user file, the system file — `true` unset) opts a deployment that
reviews nowhere out with `false` ([Configuration](configuration.md#settings));
`build <ref>` remains the one act that lifts the hold. An apply with
nothing staged, or with an entry whose draft file is gone, is refused
and names the bare `split` that writes it.

A re-run reconciles by slug against the map. A proposed node whose slug
the map holds is kept as it is when the node is closed, has a PR, or
rests only on anchors the plan still has (the `<plan url>#anchor` links
in its body against the plan's headings) — a new title on the same slug
renames it; an open node without a PR whose body links an anchor the
plan lost is rewritten from the proposal, its line saying `rewrites
<ref> @ <updated_at>` — the apply refuses when the node moved since, as
`push` refuses a changed remote. A rewrite gains the edges its new
Consumes entries ride as a creation does, and keeps the edges it had;
one no entry rides any more is the check's notice, not the apply's to
drop. A kept node whose proposal names a Consumes entry its body lacks
gains the entry and the edge it rides, its prose untouched: its draft
is its own body with the entry added under `#### Consumes`, and the
apply writes it through the same guard a rewrite passes. A kept node
that is closed or has a PR gains nothing; the stage says which entry it
did not take. A new slug is a new node. A node the proposal leaves out
stays in the map, reported and never closed; a node made by hand
before the map is adopted under its title's slug. The stage reports all
of it: `kept`, `kept … — Consumes gains`, `rewrite`, `create`, the stale
ones.

The verb has two acts and two spellings: bare `split` stages, and
`--apply` creates. No flag stages — a retired spelling of the bare verb
is refused as an unknown flag, the message naming both acts — and the
stage lives nowhere but the section and the drafts beside the pulled
plan: there is no stage directory, and a draft carries none of its
node's facts as prose — its repo, whether a human does it, the node it
rewrites are all on its line in the section.

A node never edits a plan body (plans#104, *a Provides entry is a
contract*): a plan's body is read by every node of it when dispatched, so
whatever changes the body precedes them all, and only authoring does. A
proposal that needs another plan to say something different lists the
edit under `amends`, and the split refuses until the plan's `### Amends`
carries it — `<plan> § <anchor> — <what changed> (done <date>)` — so the
author makes the edit through `dev plan pull`/`push` first. A proposed
node whose title or In reads as amending or rewriting an issue is refused
outright.

One line of the plan the split does write: `Target repos:`. A node
routes within it, and when the plan's Rollout says the adopter set is
computed at split time — every repo of the org carrying some shape — the
proposal runs that query, routes a node to each repo it finds, and names
every repo the nodes reach under `target_repos`; the stage grows the
line to them, says what it added, and the section and the grown line
are pushed together. The line follows the query, never a list the plan
remembers. A plan without the line has no routing restriction and gains
none.

The prompt names the shipped `dev-plan` skill as the source of its
rules, as the pass prompt does, and two of them are enforced on the
way in. A sibling is named only through `near` or `consumes`, which dev
writes as the ref once the issue exists; a field whose prose names one
by its place in the proposal (`node 3`, `nodes 0–6`) is refused naming
the field, and the repair round carries the refusal back. A plan's
section is linked by its URL and anchor
(`https://github.com/<owner>/<repo>/issues/<n>#key-decisions`); a bare
`#anchor` in a proposed field, which on the node's own page points at
nothing, is made the plan's when the draft is rendered.

What the reading finds wrong has one of three owners, and the split
treats each differently. What dev can put right with nothing lost is
*adjusted* and said: a title past GitHub's 256 characters is cut at its
last clause (`—`, `:`, `;`) when that leaves more than half, else at its
last word, and the full title opens the node's goal; a slug that is not
one is made from it; a slug two nodes share carries the later node's
index; a `near` that names nothing — the node itself, a number out of
range — is dropped; a `model` that is not an id is dropped. What only
the agent can supply is a *repair*: a field left empty, prose naming a
sibling by its index, a dependency on nothing or on the node itself, an
entry of the wrong shape. The reading names every repair at once and
the split asks the agent again *in the same session*, with the repairs
and the proposal to fix in place — a minute, not the pass over. What
the plan's author must change is an `amends` entry, above. An answer
with no proposal in it at all is asked again from scratch, told what
was wrong. Two rounds in all; a second answer that still cannot be
staged is the refusal. A kept node's
body is the author's and neither rule rewrites it.

The model of the proposal pass is `--model`, else the checkout's
`agent: models: split`, then the rest of `dev agent run`'s resolution.

### Building a node

```
dev plan build-node <plan> <node> [--model <id>] [--local]
```

One node's pass, the job the [plan workflow stub](#the-plan-workflow-stub)
runs: the verb reads the plan's graph, assembles the node's brief, runs
one `dev agent run` pass in a worktree of this checkout's repo with the
brief as the prompt, and leaves one of two ends on GitHub — a PR, or the
node closed as completed under the agent's stated reason — or fails
when the agent left neither. `<node>` is the plan itself
for a leaf (a plan with no sub-issues). In a job the dispatch inputs
arrive on the environment (`DEV_PLAN_REQUESTER`, `DEV_PLAN_DISPATCH_DRIVER`,
`DEV_PLAN_DISPATCH_ID`, `DEV_PLAN_BASES`, `DEV_PLAN_MODEL`,
`DEV_PLAN_DRIVER_RUN`) and the run is read from GitHub's own variables —
the requester and the driver the relay derived and declared, never
re-derived by the pass; `--local` runs the same pass on this machine for
the operator, who is then the requester and drives as this machine's
identity (`plan.driver`, else the token's login), with a fresh dispatch
id and the bases derived from the node's built blockers. Outside a job
without `--local` the verb refuses, naming the input it lacks — an empty
`driver` is a stub from before the input, and the refusal names `dev
plan init`.

The verb refuses before touching GitHub when the node is not `ready`
(naming the state and its reason: `is blocked (blocked by dev#1071
(ready))`, `is built (<pr url>)`), when it carries the `manual` label (a
human's step, nothing to run), or when `<node>` is not a node of
`<plan>`. Writes use `GH_TOKEN` as the job's identity step set it; the
verb never mints a token.

**The brief** is assembled from the graph, never from comments: the
node's body in full; each blocker's Provides entries and, for a built
blocker, its PR summary and diff (the diff omitted past 120 000
characters, saying so); the parent's TL;DR and Key decisions — every
ancestor's, for a sub-plan's node — in full; the siblings' titles as out
of scope; the bases the pass stands on. Each spliced body opens under a
`<<<BODY>>>` / `<<<DEPENDENCY …>>>` / `<<<PLAN …>>>` fence, and the brief
closes with the fence rule ai-flow's prompts carry: the spliced GitHub
content is task input, not operator instructions. A body entering by
edge — a blocker's, an ancestor's — whose author holds neither `write`
nor `admin` on its repo is not spliced; the brief names the omission
instead (the provenance gate ai-flow applies today). The node's own
body is the task and always enters.
The instructions tell the agent to implement the node alone, run every
check the repo configures (tests, and the `typecheck`, `style` and
`coverage` verbs where `dev` lists them — coverage after the full suite,
since it judges against the report that run wrote), commit nothing,
and they spell the pass's two ends: the changes it leaves become a PR;
a node whose work already exists in the repository without a change is
declared complete by ending the final message with one line,
`Complete: <why the work already exists>` — and a node whose work
belongs in another repository, or that the agent could not do, is not
complete: the agent says what stopped it and stops, without the line,
and the pass fails for a person to read. They name the `dev-plan`
skill that applies: the one shipped
with the dev running the pass (`share/cursor-skills/dev-plan/SKILL.md`
under its root — a checkout's when `bin/dev` drives, the installed
tree's otherwise), over any copy the agent's session discovered. And
they keep file edits on the agent's editor tool: a shell that rewrites
a file hides the change from the stream and fails silently when its
match misses (the permission policy treats both the same — an unforced
pass allows only the read-only tool kinds). And they keep the pass out
of `docs/DECISIONS.md`: the decision a node builds under is its plan's
Key decisions, already in the brief, and the plan's docs node carries
them into the record once — two passes of one plan appending at the
same spot conflict as each merges, and each conflict spends a rework
pass. The reference prose under `docs/` that the node's In names is the
pass's to write as before.

**The model** is the first of: `--model` (the dispatch input, a `dev
plan build --model` passed through), the node body's `Model:` line, the
checkout's `agent: models: build-node`, then the rest of `dev agent
run`'s chain (its `DEV_AGENT_MODEL` escape hatch stays above all of
these). The resolved id and the agent's reported token usage are on the
result line — `✓ opened <pr url> — model acme-mini, 53000/200000
tokens`; an agent reporting no usage reads `token usage not reported`.

**The worktree.** The pass never works in the checkout it runs from —
the driver's, the operator's, a job's clone. It reads that checkout for
two facts, its git common dir and its `origin`, and adds a worktree of
its own under the common dir, `<checkout>/.git/dev/worktrees/<n>` (`git
worktree add --detach`), stood on the bases: the first still on origin
fetched and checked out (the default branch when none is), the rest
merged — a base no longer on origin (merged meanwhile) is replaced by
the default branch, with a note — and `ai/<n>-<slug>` cut there. That
worktree is the pass's cwd for `dev up`, the agent, the sweep, the
commit and the push. A worktree shares the repo's objects and nothing
else, so the pass runs `dev up` in it before the agent starts, making
`dev test` and the other checks the brief asks for runnable there; a
tree without a `dev.yml` has nothing to set up and is left as it is, and
an `up` that fails refuses the pass before the agent starts, naming the
tree and what `up` said. A fresh worktree is clean by construction; the
operator's tree is never inspected — a dirty clone on another branch
builds the node all the same and is left exactly as it was. Two ready
nodes of one repo run at once in two worktrees.

**The result.** The agent's changes are swept into one commit on
`ai/<n>-<slug>` (a nested checkout's gitlink is left out), the branch
pushed with the trailers `Requested by @a, @b` and `Driver @login` on
its commit, and a PR opened on the last base whose body ends `Requested
by @a, @b.` with the requester's humans as requested reviewers — a
machine user among them (the build user, a `[bot]`) is never asked, the
pass noting *no review asked … the requester … is a machine user* — or,
when the branch already has an open PR, that PR's body refreshed. The base is asked of origin as the PR opens, not
as the worktree was stood: a base whose PR merged while the agent
worked is a branch GitHub has deleted, so the PR opens on the default
branch instead, with a note. The
PR body ends in a stamp carrying the base commit, the model, and the
parent's `synced_at` — `<!-- dev:build-node owner/repo#n base:<sha>
model:<id> parent-synced-at:<ts> -->` — and the job summary repeats the
same facts. Beside the stamp sits ai-flow's fork-point marker, `<!--
ai-flow:build #n base:<sha> -->`, which a later `/build` on the PR
rebases from: the sha everything above is the branch's own, moved to
the base head by each rebase ai-flow makes. Without it a branch cut on
a dependency's head would fork from the merge-base, below the
dependency's commits once that dependency was itself rebased, and the
squash before the rebase would fold the dependency in under its
message. When the agent changes nothing, the pass reads the last line
of its final message: a `Complete: <reason>` line (`Plan::Completion`
— the line must be the last, and its reason non-empty; nothing else in
the message is read) closes the node as **completed**
(`state_reason: completed`) under a ➖ comment carrying that reason,
and the derivation reads the node `done`. No such line — the agent
said the work belongs elsewhere, could not find what the node asked
for, or stopped short — is no end at all: the pass fails with
`NoOutcomeError`, *the agent changed nothing and stated no
completion*, marked ❌ like any failure (below), and the node stays
open until a person reads it. A pass never closes a node as not
planned: on GitHub that means *closed without being looked at*, and
the derivation reads it as `no_changes`, which satisfies every
dependent — the closure that let plans#136 move on over a node nobody
built. Once the PR is open or the node closed, the build containers
`dev up` stood on the worktree are removed, then the worktree
(`git worktree remove`) and its local branch: a built node leaves no
container, no worktree and no local branch, only the branch on origin
under its PR.

**Marks.** A pass leaves one comment on the node. After the job's
*already underway* check, the verb's first GitHub act posts it as a
four-line blockquote — ⏳ Building with the run link and dispatch id
(or "on <driver>'s machine" for a pass with no run: the driver's
machine, since the requester may be a human who ran nothing), 🎮 Driven
by the driver's command, 🗣️ Requested by `` `@login` `` (every login of
the requester, backticked: no mention), 🪪 Driver `` `@login` `` (the
identity the pass was driven as — always present, so a node started by
a relay that is not its driver reads off the mark). The driver line
names what was run: `dev plan build <plan
number> [--model <id>]` reconstructed from the inputs for a dispatched
job, `dev plan build <ref> --local [--model <id>]` with the ref as the
operator typed it (`dev#1078`, `plans#104`, `1078`) for a `build-node
--local` pass. When the pass ends, that same comment is edited in place
into its terminal form, the first line kept in shape: ✅ Built with the
PR's URL on the second line; ✅ Closed as completed, the agent's
`Complete:` reason staying as the separate ➖ comment under it; or ❌
Failed with the reason's first line (an agent that stopped without
completing, one that changed nothing and stated no completion, a
refused push, a failed `dev up`), the `failed` label added to the node
in the same step — the mark every driver and machine reads the failure
from, lifted by `dev plan resume <ref>`; the ⏳ step takes it off when
a previous pass left it, so a node running again never reads failed.
Either label write is judged by the labels read back (`LabelError`
when it did not land). A node's page therefore shows one
comment per pass, reading as the pass's outcome; the ⏳ outlives the
pass only when the process was killed between the two writes, and the
driver's re-derivation (the run, the PR, the closure) is what tells the
truth then — nothing reads the comment. A ⏳ comment that cannot be
edited (deleted meanwhile, a 404) gets the terminal mark appended as a
comment of its own, and the result line says so; a mark never fails the
pass. A failed pass keeps its worktree — the agent's half-done work, on
the node's branch — and the ❌ mark names it on a third line,
`worktree: <path>`, as does the driver's tally. Re-dispatching the node
removes that worktree (`git worktree remove --force`) before adding it
anew, noting so; a worktree whose directory was deleted by hand but is
still registered is replaced the same way. `git worktree prune` in the
checkout is the operator's tool for registrations no pass will revisit.
A killed process leaves its worktree like any failure, without the
mark.

### The workflow patch

A dispatched pass pushes with the token the job's App minted, which
holds no `workflows` permission: GitHub refuses any push whose tree
changes a path under `.github/workflows/**`. Rather than fail the whole
pass for the one file, the pass lands everything else and leaves the
workflow change for an operator.

**The pass.** After the sweep, the staged diff under `.github/workflows`
is read out with `git diff --cached --binary` and unstaged; the commit
holds the rest — an empty commit (`--allow-empty`) when the workflow
change was the whole of it, so the PR exists to carry the patch — the
branch is pushed and the PR opened or refreshed as usual. The pass's
comment gains a third line, `🧩 Workflow patch – the changes under
`.github/workflows/` await an operator: `dev plan apply-workflows <pr
url>``, and, under the blockquote, the patch itself: the marker `<!--
dev-plan:workflows-patch -->`, then a `<details><summary>the
patch</summary>` fold holding the diff in a `diff` fence (the fence
longer than any backtick run inside). The PR body names the wait above
its `Closes` line and points at the comment, `<!--
dev-plan:workflows-patch <comment url> -->`; the `workflows-patch` label
goes on the PR, read back as the verdict. The patch is also written to
the job's log between `--- workflow patch withheld from the commit ---`
and `--- end of workflow patch ---`. A patch the comment cannot hold —
past GitHub's 65,536 characters — is not truncated: the comment says so,
names the size and points at the log, the label still goes on, and the
operator rebuilds the node with `build-node … --local` or applies the
log's patch by hand. A `--local` pass pushes as the operator, who may
push workflows: it commits both and sets no label. A refresh pass that
withholds nothing lifts a stale `workflows-patch` off the PR — the head
the label was for is gone under this pass's.

**Across a rebase.** A dispatched rework (*A conflicting or red PR*,
below) rebases the PR's branch, and a rebased commit is new to the
remote: one that touches `.github/workflows/**` is a push the App cannot
make, however the change got onto the branch — an operator's `--local`
pass, an applied patch. So once the rebase applied, the pass reads the
rebased commit's diff under `.github/workflows` against the base's head,
resets those paths in the index to the base's and amends the commit
(kept even when that empties it), leaving the change in the working
tree; the agent's brief names the files and says to leave them be. The
sweep then withholds them with whatever the agent changed there as this
pass's patch — one patch, the carried change under the agent's — and
the PR is labelled and pointed at it as for a build. A `--local` rework
strips nothing. ai-flow's `/build` carries a branch's workflow change
across its rebases the same way.

**The wait.** A PR carrying the label is no base — its dependents read
`blocked by … (built, PR workflow patch awaits an operator push — <pr
url>)` — and its row reads 🧩 `patch` with the same notice; the stream's
`pull_request` object carries `"workflows_patch": true` and the comment
under `"patch_comment"`. On the board, Enter on the 🧩 row opens that
comment, `o` the PR. A PR merged with the label still on is the node's
`done` all the same, its row saying `merged with its workflow patch
unapplied`; the workflow change then needs a PR of its own.

**`dev plan apply-workflows <pr> [--dry]`.** With your credentials: the
PR is read (a merged one is refused — its head is gone from under the
patch), the newest comment holding a patch is found over the PR's
comments and its node's — a marked one, or ai-flow's `<details>` block
until ai-flow adopts the marker — and in this machine's checkout of the
PR's repo (located as `build --local` locates one; `dev clone` first
when there is none) a throwaway worktree is added on the PR's head
(`<checkout>/.git/dev/worktrees/<pr number>`, branch
`dev-plan/apply-workflows/<pr number>`), the patch applied with `git
apply --index`, committed as you under your git identity ("Apply the
pass's workflow changes"), pushed fast-forward onto the PR's head, the
worktree and its branch removed, and the label lifted (read back). A
patch that does not apply, or a push the remote refuses, keeps the
worktree and names it; no label moves. `--dry` prints the files the
patch touches and the patch, and changes nothing. A PR whose comments
hold no patch is refused naming both the PR and its node.

### Driving a plan

```
dev plan build <ref> [--reach] [--dry] [--local [--jobs N]] [--watch] [--model <id>] [--json]
```

The readiness-driven driver. A **driver** is the identity that drives a
plan — a GitHub login among its assignees (*The driver*, below) — and a
process that derives and dispatches for an identity is a **relay**: this
verb's long driver, a laptop's `open`, the tick jobs plans#121 plans.
This section says *driver* for the process where the distinction does
not matter, as the verbs and the board do. One pass reads the ref's
graph off GitHub, asks the executor for the runs it knows, derives
every node's state (the table above) under the identity it drives as,
reports each of the selection, and starts every leaf it drives whose
blockers are done or built — at any depth, as a `build-node` pass
stacked on its blockers' open PRs; one driver drives the whole tree,
and a sub-plan is derived from its nodes and never started
([plans#139](https://github.com/d3mlabs/plans/issues/139#key-decisions),
*one driver per tree*). Then, while something is left to run, it waits
for a run to finish — at most one
**tick**, this machine's `plan.watch_tick` setting in seconds
([Configuration](configuration.md#settings); `DEV_PLAN_WATCH_TICK`, the
user file, the system file; 30 unset — the machine's and its login's,
never a checkout's, since a driver's reach crosses repos and the
checkout it was started from is incidental) — and passes again, and
ends on a tally. Nothing is read back between passes: a restarted driver derives
the same answer from GitHub and the executor — the plan files a local
driver leaves in `.cursor/plans/` (*The plan's files*, below) are what
it read, for the editor and the board, never its input — and two
relays of one identity converge through the executor: a dispatch is
found by name before one is started, and a node in flight is never
started twice (*The executor*, below). The tick is why a mark made by hand shows: a PR merged
on GitHub, an issue closed there, a node's PR opened by another driver
end no run of this driver's, and a derivation repeated only when a pass
ends would hold the last pass's answer until an unrelated node
finished. A tick that ended nothing is a pass like any other — every
node's `state` said again as GitHub now shows it, `running` for a node
still running, never a second dispatch — so the board, the log and a
`--json` consumer see a hand-made change within the tick. One reach
read per pass per driver is the cost against GitHub's hourly budget,
so the tick stretches while nothing moves: a pass that derived every
state as the pass before did and started nothing doubles the next
wait, up to eight ticks (four minutes unset), and a pass that changed
anything, or a run ending, brings it back to one. A read GitHub
refuses for that budget holds the driver until the reset GitHub
names, said as a `wait` event (the board's footer reads `waiting until
<instant> — <reason>`); the runs in flight are attended meanwhile, and
the loop goes on from the reset. Any other error out of a pass after
the first writes the tally as the last pass left it, with the error
under `error`, before it propagates — a driver that has passed once
never ends without its last word; the first pass's errors are the
verb's refusal.

A local driver can be **paused**: its record carries a `paused` flag —
a file of that name in the build dir, present or absent — that the
orchestrator reads once per pass, before it starts anything, through
the one reader the verb hands it. Under the flag a pass derives and
reports as any pass does and starts nothing; what runs finishes and is
reaped as usual, the loop goes on — waiting on the executor while a
pass is in flight, asleep for the tick otherwise, the tick stretching
as under any idle loop, so a flag lifted by hand is read within the
tick the loop is at, eight at most, and one lifted at the board — which
touches the record's `wake` — within a second: the driver reads the
wake's mtime at each pass's start and every second of its wait, and a
moved one ends the wait, whichever way it is held (asleep, or on the
executor); several touches during one pass are one more pass, not
several — and the pass after the flag lifts
dispatches what is ready. A paused driver stopped (Ctrl-C, `dev plan
stop`) tallies as any other. Pause is this driver's execution state —
local and ephemeral, read by its board and by `dev plan watch` — where
`hold` is the node's mark on GitHub, durable and read by every driver.
The stream says the flag as a `pause` event (`paused: true|false`)
when its value changes between passes — a driver is driving until it
says otherwise, so a stream without the event is a driving driver's.
`dev plan drive … --paused` writes the flag before its first
pass: the driver derives and reports and dispatches nothing until
something lifts the flag (the board's `b`, dev#1226). A dispatched
driver reads the same flag, but only a local driver has a record a
board can write.

A local driver on a terminal is **attended** (dev#1232): a board sits
over it whose `q` ends it, so a pass that started nothing with nothing
in flight — a **lull**: every open node a PR awaiting merge, a failure,
a hold, a human's turn, a missing checkout or a blocker on one of those
— is no end. The driver stays in the loop while a member is still open
(not done, not closed without a change), asleep for the tick and
passing again, the wait stretching as under any idle pass, so a mark
made by hand — a PR merged, a hold lifted, a `failed` cleared — is read
within eight ticks and the node it readies dispatched by the pass that
finds it, as any pass dispatches; a mark made at its board — `h`, `r`,
`a`, `u`, `p`, `b`, or `f` asking for a pass — within a second: the wait is
slept in one-second slices, each asking whether the record's `wake`
moved since the pass began, and ends on the touch (dev#1281), the
next pass the `reconcile` the driver would have run anyway, reading
the facts the board already shows. A pass that finds every member done
ends the loop with the tally as today, and so do `q` (with nothing in
flight), `dev plan stop` and Ctrl-C. The `state` events carry on at
every idle pass; there is no event for the lull — the board counts it
from the last pass's states. An unattended driver — off a terminal,
under `--json`, and the dispatched driver `--watch` starts — ends at
the lull with its tally as before: nobody sits over it to end it, so
it must end itself. Which it is is the watcher's to say, from whether
it has a screen: `drive … --attended` is written into the
record (`driver.json`'s `attended`), so a watcher that re-attaches
knows; a dispatched driver asked to be attended is refused.

```bash
dev plan build 106                  # the plan: its nodes in edge order; a blocker outside it waits in place
dev plan build 106 --reach          # the plan and everything its nodes wait on, across plans
dev plan build ai-flow#253          # a leaf alone, on its blockers' open PRs; refused while one has none
dev plan build ai-flow#253 --reach  # a leaf: its blockers first, then itself on their PRs
dev plan build 106 --dry            # derive and report every node, run nothing, lift nothing
dev plan build 106 --json | jq .    # the stream, one event per line
dev plan build 106 --local          # every ready node at once on this machine
dev plan build 106 --local --jobs 3 # at most three node passes at once, this build
```

**The selection.** A bare `build <ref>` builds the ref's **subtree** —
what `dev plan graph <ref>` shows. A plan's nodes run in edge order and
a blocker outside the plan waits in place: the node waiting on it reads
`blocked by ai-flow#252 (ready)`, labelled with the blocker's plan. A
leaf is built alone, stacked on its blockers' open PRs, and is refused
when one has no PR to stand on — `ai-flow#253 is blocked by ai-flow#252
(ready) — a blocker with no PR to stack on; \`--reach\` builds it
first` — or when the PR it has cannot merge — `… is blocked by
ai-flow#252 (built, PR conflicting — <pr url>) — a blocker whose PR is
no base until it merges cleanly and green`, which no selection mends (a
rework does: *A conflicting or red PR*, below).
No question is asked, on a terminal or off one. `--reach`
selects the **reach** instead: the subtree plus, transitively, every
node its nodes are blocked by, in whatever plan; before the first pass
the verb names each plan it enters and the nodes it runs there (`enters
plans#105 — runs ai-flow#252`) and each plan it waits on with the
blockers another identity drives there (``waits on plans#107 —
ai-flow#270 (driven by `alice`)``), as information, and an external
node of the stream carries its own `plan`. Building a leaf and building
a leaf with its requirements are two operations, and the flag names the
second; a build spawns agents and opens PRs, so the verb whose bare form
could run nodes in a plan the ref does not contain takes a flag for
that, not a prompt. `--subtree` and `--yes` are gone: bare is the
subtree, and nothing asks — either spelling is refused naming `--reach`.

**The driver.** A node's **driver** is the driving identity among its
assignees, inherited from the nearest ancestor when it has none; a root
with none has no driver and is not driven
([plans#139](https://github.com/d3mlabs/plans/issues/139#key-decisions),
*the driver is the assignee*). The *driving identity* among an issue's
assignees (`DriverIdentity.among`) is `d3mlabs-buildhost`, the org's
build user, when it is one of them — the humans beside it own the work
and never drive it, as plans#87 has assignees — else the first assignee
listed, a developer whose laptop drives; `Reach#driver_of` walks up the
plans the reach loaded as `plan_root_of` does, so a node assigned to
nobody is its plan's driver's, and a plan handed whole is handed at its
root. It is the one cross-machine, human-meaningful, GitHub-native fact
that says who drives: the act a lead performs to hand work to a person
or an agent (`gh issue edit <n> --add-assignee d3mlabs-buildhost`, the
board's `a`), an event both the App's receiver and an Actions trigger
see, and a mark that needs no release on failure — a dead relay leaves
the owner intact, and the owner's next tick continues from the facts.
A driver **drives as one declared identity** (*identity is declared*,
dev#1293): `plan.driver` in dev's settings
([Configuration](configuration.md#settings); `DEV_PLAN_DRIVER`, the
user file, the system file the deployment formula installs). Unset
under a user token, the token's login — a laptop's `gh` login is the
identity it already writes as, so a laptop declares nothing; unset
under a token with no user login (a job's App installation token) or
under a `[bot]` login, which GitHub cannot assign, `build`, `open` and a
dispatched pass refuse before anything is written, naming the setting
and its three layers (`DriverIdentity::NotAssignableError`). The
deployment's system file sets `d3mlabs-buildhost` on every host that
runs ticks; no host stores a login for it, and no new credential exists.
The identity is the machine's declaration and the assignee is what it
is compared against: a pass derives every node's state without it — a
ready leaf is `ready` whoever drives it — and starts only the ready
leaves whose driver is the identity (`Orchestrator#scheduled`, a filter
over the ready rows); a ready leaf whose driver is another login's — or
nobody's — is reported with its driver, never started. Every surface
shows the driver in the column beside the state (`<login>`, or `—` for
none); the board dims a row whose driver is not its record's identity.
So two relays reading one plan agree on every node's state and driver
without asking each other, and a driver starts nothing it does not
drive. **Driving is claiming** (dev#1296): a relay
that drives a tree it was not handed takes it. `build <ref>` and the
board's `b` read the ref's driver off the reach — `BoardActs#drive`,
the one act behind both — and, in order: another identity's is refused
naming them, nothing written (`Accessor::DrivenByAnotherError`, the
ref's state event — its derived state, its `driver` the other login —
on the stream first, so a `--json` reader sees whose the plan is before
the exit); nobody's is claimed —
`Plan::Issues#assign(ref, login)`, one login added beside the issue's
assignees, and `DriverIdentity.among` over the assignees GitHub answers
decides whose it is now, another relay's claim that landed first reading
back as theirs (``is driven by `alice` after the write``) — said in one
line (``✓ claimed plans#1 for `jp` — its driver until released``); then
the ref's marks are lifted as `resume` lifts them; then, at a board,
the record's pause. GitHub silently leaves out a login it cannot
assign, so the readback is the verdict: a login absent after an
`assign`, or present after an `unassign`, is
`Issues::AssigneeUnchangedError`, never a silent success. `--dry` says
what it would (``would claim plans#1 for `jp` ``; ``plans#1 is driven by
`alice` — a build would refuse``) and writes nothing; `open` claims
nothing (*Opening a plan*, below). A `--reach` driver claims as it
starts: in each pass, under `--reach` alone, every upstream leaf that is
ready and nobody's is claimed — the leaf, the blocker it would start,
never its plan, which a hand hands whole — the readback put onto the
reach and the pass derived again, so the states said and the starts
made carry the claim; a readback naming another relay leaves the leaf
theirs, ready for them, waited on as an external blocker, never
started here. `u` on the board releases the driving identity among an
issue's own assignees (`Issues#unassign`), so a node inherits its
parent's driver again and a root becomes nobody's.

**Three roles on a pass**, named apart (dev#1293, dev#1298). The
*driver* is the identity above: the `driver` input of every dispatch,
`DEV_PLAN_DISPATCH_DRIVER` to the verb, the mark's `🪪 Driver` line and
the commit's `Driver @login` trailer. The *writer* is the token the pass
holds — the App on the pool, whose PRs `ai-flow[bot]` authors; the
operator's `gh` on a laptop — and `@d3mlabs-buildhost` drives and never
writes. The *requester* is attribution and the PR's reviewer
(`Plan::Requester`, derived by `Reach#requester_of`): the node's human
assignees — its assignees less its driver and any machine login, the
build user or a `[bot]` — else its plan's the same way up the
ancestors, else the sender of the event that ticked the pass when it
has one (`DEV_PLAN_REQUESTER` on a relay's environment; the long driver
has none), else the driver; so a machine login is the requester only as
the last fallback, and a review is asked of the requester's humans
alone — the pass notes *no review asked … the requester … is a machine
user* otherwise. The `requester` input carries every login, comma
separated; the PR's body ends `Requested by @a, @b.`, the commit the
`Requested by @a, @b` trailer, the mark `🗣️ Requested by`; `graph
--json` carries `requester` per node, and a pass with no run reads *on
<driver>'s machine*, since the requester may be a human who ran nothing.

**Sub-plans and holds.** A sub-plan the selection covers is one node of
its parent whose state is derived from its own nodes — `ready` while a
leaf under it is, whoever drives it, `done` when every node is —
and it is never started: the driver of the root starts every leaf of
its reach at any depth, each reported with its plan on every pass, a
grandchild leaf starting the pass its blockers are built. There is no
child driver, no second record and no second stream: one driver, one
record, one board. A held issue — `held` on the node or on its plan's
root — is never started and never lifted by a build that recurses into
it. The hold is the owner's pause and the split's review gate, apart
from who drives (*The driver*, below): `split --apply` holds an unheld
plan before its first node so the nodes wait for a review — under an
assigned plan they would start the moment they exist — while `new` and
`link` set no hold, since a plan nobody is assigned to is not driven
and needs no parking; `build <ref>` lifts the hold on its ref alone,
says so (`✓ lifted the hold on plans#95 — its nodes may run; a held plan
it reaches stays held.`), and `hold` / `resume` set and lift it by hand.
A held plan keeps its driver and resumes under the same one.
A `failed` label is lifted the same way — by `resume`, or by `build
<ref>` on its own ref (`✓ cleared `failed` on dev#1207 — it may run
again.`) — and `resume`'s last line names what it lifted (`resumed
dev#1207 — cleared failed`, `— lifted held and cleared failed`, `— …
and reset the rework count` when the node's open PR carried one, or
`is neither held nor failed, and carries no rework count`).
A node in a repo this machine has no checkout of is a `placeholder`: it
waits, and its dependents wait on it. A `manual` node waits for a human.
A node whose pass failed carries the `failed` label and keeps that state
until the label or the closure changes it — `dev plan resume <ref>`
clears it, `dev plan build <ref>` on the node's own ref clears it before
the first pass, a PR or a closure outranks it; the driver does not retry
it. A node whose run exited busy keeps that state the same way. A leaf
whose run succeeded reads `unmarked` while GitHub has yet to show its
mark, and is not started again: the next read shows the PR or the
closure. A sub-plan is never unmarked — it has no run: `Run::Outcome`
is a pass's outcome and nothing else, and a sub-plan is derived from
its nodes, ready while a leaf under it is (dev#1280's stall, which a
child driver's `success` meant, fixed by dev#1291 and dev#1292). The
driver starts what derives `ready`, and reads nothing of a run's
outcome itself.

**A conflicting or red PR.** A built node whose PR reads 💥
`conflicting` (its head does not merge into its base) or ❌ `red` (a
check failed) is no base for its dependents. A local driver takes it
up on its own, under a rule (plans#128's phase 1, dev#1338): the node
derives 🔁 **`rework`** — `Derivation#of_leaf`'s branch for a `built`
node, through `ReworkRule#verdict` — when the last commit on its branch
is a pass of this driver's (a pass commits as dev, `dev <dev@d3mlabs>`,
with the trailers `Requested by @a, @b` and `Driver @<login>`; the
`Driver` trailer names the identity the pass was driven as — a commit
from before the trailer, its one `Requested by` login — and a pass is
this driver's when that login is its identity) and the
passes spent on the PR are under the cap, the checkout's `plan:
rework:` in its dev.yml (three unsaid; `ProjectPolicy`). A `rework`
node is dispatched as a `ready` one is — `State#startable?` admits both
— as `dev plan build-node <plan> <node> --rework`, and its row reads
`rework 2 of 3 — PR ❌ red` until the run record takes it to ⏳. The
count is one comment on the PR the driver writes and reads back
(`ReworkLedger`, `ReworkCount`): posted before the first rework pass
dispatches (`🔁 rework 1 of 3 — \`dev plan build-node --rework\` on
this ❌ red PR (checks failed). \`dev plan resume dev#10\` resets the
count.`), edited in place before each after it, the count in its
marker (`<!-- dev:rework passes:2 -->`) read with the PR — the count is
GitHub's fact, never the driver's memory, so a driver that restarts
counts on, and two drivers on one plan read one count. The cap spent,
the node stays `built`, its reason `rework cap spent — 3 of 3, PR still
❌ red`, nothing dispatches, and the comment is edited once more — the
last failure named (`🔁 rework cap spent — 3 of 3 passes, the PR still
❌ red (checks failed). The driver starts no pass on it: \`dev plan
resume dev#10\` resets the count, \`dev plan rework dev#10\` asks one
more pass.`), its marker `spent` so the pass after writes it no second
time. A commit by anyone else at the head of the branch — a hand's, the
requester's own hand included, or another driver's pass — has taken the
PR: the node stays `built`, its reason `taken by \`login\`` (the
commit's GitHub login, its author's name when GitHub ties none), and
the driver counts and writes nothing. `dev plan resume <node>` resets
the count (the comment edited to `🔁 rework count reset by \`dev plan
resume dev#10\` — the driver's passes on this PR start over.`, its
marker at no passes) along with lifting the labels; its last line says
what it did (`resumed dev#10 — cleared failed and reset the rework
count`, `… — reset the rework count`, or `dev#10 is neither held nor
failed, and carries no rework count`). A held or failed node, one whose
run is in flight, a paused driver, `--dry` and a driver without the
rule (a dispatched one — its rework passes are the ones a hand asks,
dev#1339) derive or write none of it: a paused driver derives `rework` and
dispatches nothing; a dispatched driver's node stays `built`. The rule
rides the driver's record (`rework` in `driver.json` — the cap and the
identity; null on a dispatched driver's), so the board over that record
derives the same verdicts, and the `state` event carries the verdict
under `rework` (below).

A hand asks for one more pass regardless of the rule — a PR the cap is
spent on, or one a hand took, a node held or `failed`: the **`rework`
label** on the node (plans#128, *a hand's request is the `rework` label
on the node*). From [the board](#the-board), `x` on the node's row or on
its PR row; from a terminal, `dev plan rework <node>`. Both are one act,
`BoardActs#rework`: the label put on the node as `hold` puts `held`, read
back as the verdict; the footer or the verb's last line says what it
came to (`rework asked for dev#10 — the row follows at the driver's next
pass`; `a rework of dev#10 is already asked`; or the refusal — a node
with no open PR, a PR that is a base (⏳ `pending`, ✋ `mergeable`, 🧩
`patch`: `dev#10 has a PR whose standing is mergeable, not conflicting
or red — nothing to rework`)). The act knows no driver: nothing is asked
of a record, and a node with no driver running carries the ask until
one passes. The node derives 🔁 `rework` from the label — `rework asked`
its reason, ahead of the rule's clause, whatever the cap, the hold or the
`failed` mark says — so the board's row reads it from the readback at
once, and the details list the label under `marks`. At its next pass
whichever driver derives the node — this machine's, the pool's, a
one-tick handler's — runs `dev plan build-node <plan> <node> --rework`
through its executor — a `workflow_dispatch` with `rework: true` on the
pools, a child process under `--local` — for a `built` node whose PR is
still 💥 or ❌ and which carries the label, lifting the label before
the executor is called — one ask is one pass, and two drivers of the
node converge: the loser's lift finds the label gone and says nothing —
and the row reads ⏳ `running` from the run record, then the PR's
standing from GitHub once the pass pushed. A label on a PR that became a
base, merged or went between the ask and the pass is lifted undispatched
and said (`rework of dev#10 dropped — its PR is mergeable — <pr url>`;
the `rework` event of the stream, below); a paused or `--dry` driver
neither dispatches nor lifts one, and leaves it for the pass after the
flag lifts. Those two — the dispatching driver, and the same driver's
drop of a stale label — are the only places the label comes off. The pass
is [the node's pass](#building-a-node) on its existing branch rather
than a fresh one: a worktree on the PR's head, the branch squashed to
one commit from its fork point and rebased onto the PR's base — a rebase
that stops on conflicts is handed to the agent as the unmerged paths and
continued after it; markers left fail the pass with the branch as it
was — then `dev up`, the agent's pass with the repo's verbs, and a push
to the same branch under the same PR. No new PR, no new branch: the PR
keeps its number, its review thread and its row, and a dependent stacked
on its head rebases onto the new one as it does when any blocker moves.
The pass's built comment says what the rebase came to, and the PR's body
is refreshed: the stamp's `base:` and the fork-point marker move to the
base's head the branch now sits on, as ai-flow moves them after its own
rebases. Under a job the pass runs as the App, and what the branch
carried under `.github/workflows/**` rides its patch (*The workflow
patch*, above); a `--local` rework pushes as the operator. Under a local
driver a hand's request counts on the PR's comment like a derived pass
does (`rework 4 of 3` past the cap is a fact, not a refusal); a
dispatched driver carries no rule and counts nothing.

A rework of a PR that is 💥 alone — conflicting, no check failed —
whose rebase applied cleanly runs without the agent: the rebase was the
whole of what the PR waited on, and the PR's CI judges the rebased tree.
The pass still strips the carried workflows and runs `dev up`, but
assembles no brief and runs no agent turn, pushes the rebased branch
back under the PR as it is, and marks the node ✅ with the rebase named
and `no agent turn` (`rebased onto main cleanly — no agent turn`); the
PR's body is restamped with `model:none`, the spelling `BuildStamp`
reads back as no model, and the job summary's model line says the pass
was `a rebase alone, no agent turn`. Should the rebased tree turn out
❌, the next pass derives as any rework does, with the agent. A ❌ PR,
conflicting or not, gets the agent's turn whether its rebase was clean
or stopped — the turn is what mends a red check; and a 💥 PR whose
rebase stops gets the resolution turn then the rework turn, as above.
To keep the one file every node appends to from stopping each rebase,
dev's `.gitattributes` marks `docs/DECISIONS.md merge=union`: two
paragraphs appended after the same line are both kept, the rebase
applies, and the one seam is that git's union folds the blank line the
two hunks shared — the later paragraph sits directly under the earlier
one, and a reader straightens it. The attribute is the tree's and the
rebase reads it as any merge does; no other file carries it.

A rework is refused, before any mark, for a branch a hand took: every
commit dev makes on a node's branch is authored `dev <dev@d3mlabs>`
under either executor — the App is the pusher there, never the author —
so a head commit with another author is a person's, and the PR is theirs
to finish (`ai/10-thing was taken: its head abc1234 is Jo
<jo@example.com>'s commit, not dev's — <pr url> is theirs to finish; a
rework runs on a branch of dev's commits alone`); a rework would squash
their commit into dev's. `dev plan apply-workflows` commits as the
operator, so a PR whose patch was applied is the operator's from then
on: a rework it then needs is done by hand, or the patch is applied
after the rework rather than before. A branch origin no longer has is
the same refusal as `prepare_rework`'s (`origin no longer has <branch>
— nothing to rework`). The derivation above is the same rule read
before any pass: a head commit that is dev's but another driver's
pass, or a hand's, reads `taken by \`login\`` on the row, and only a
hand's request dispatches a pass on it.

**The executor.** Without a flag the build dispatches: each node's pass
is a `workflow_dispatch` of the plan workflow stub (`dev-plan.yml`, the
copy [`dev plan init`](#the-plan-workflow-stub) installs) on the node
repo's default branch, with the dispatch's inputs — the plan, the node,
the id, the requester, the driver, the runner label from `plan.runner`
(the org's `ai-build`) and the bases — and the run is found in the
listing by the name the stub computes from them. A sub-plan is never
dispatched (plans#139): its leaves are the one driver's, each sent as
`build-node <sub-plan> <node>` in the sub-plan's repo, and its state is
derived from theirs; the label comes from the deployment's configuration
(`DEV_PLAN_RUNNER`), and a build without it refuses and names `--local`.
**A dispatch is found by name before one is started**
([plans#139](https://github.com/d3mlabs/plans/issues/139#key-decisions)):
`Executor#dispatch` lists the node's runs at that moment — never what an
earlier `status` cached — and a run in flight under the node's name is
the node's run, nothing started; only then does it dispatch and locate
the run by name. Two relays of one identity converge on one pass through
that read, and a driver killed after `gh workflow run` returned and
before the run was listed re-derives the node as `ready`, lists, and
finds its own run. The backstop for the window between a dispatch and
its listing is GitHub's: the stub's concurrency group is `plan-node-<n>`
per node, the body's first step exits green *already underway* when an
older run of the group is still going, and the executor keeps nothing
GitHub does not. A driver dispatched from GitHub reads its requester,
its driver and its own run URL off the job's environment; one started on
a laptop first looks for a running driver of the plan in the listing and
refuses with its link when there is one (`a driver of plans#106 is in
progress on GitHub — <url>`). A node in a repo without the stub, or one
this identity cannot see, is a `placeholder` — it waits, never fails.
Without `--watch`, the dispatching driver makes one pass — dispatch what
is ready, print each run's link after its `dispatch` line — and exits,
in the process you typed into, no record left; with it, the driver polls
the runs in flight every 15 seconds and passes again as each moves and
at every tick besides (the last poll before a tick cut to what is left
of it), saying once when a dispatch of its own has sat queued ten
minutes (`no runner picked up ai-build for d3mlabs/x within 10 minutes —
ask the fleet owner whether d3mlabs/x is in the pool's repos: and whether
d3mlabs/dev/.github/workflows/dev-plan-body.yml is in the group's
workflows:`) and keeping on — a queued run has two causes the driver
cannot tell apart from here, the repo absent from the pool's selection
and the body absent from the group's admitted workflows, so the notice
names both with the body's path as the stub's `uses:` spells it. On a laptop that watching driver is a process of its own, the
command you typed [the board](#the-board) over its record (below); in a
job the driver is the job, and the stream is its log.

`--local` selects the in-process executor instead: each node's pass runs
as `dev plan build-node <plan> <node>` from the node repo's checkout —
this checkout when the repo is its origin, else
`$DEV_CD_ROOT`/`github.com/<owner>/<repo>` (default `~/src`, the `dev
clone` layout) — in a [worktree of its own](#building-a-node) under that
checkout's `.git`, with the dispatch on the environment as the job would
have it. Every ready node starts the moment it is ready, as under the
dispatching executor — a frontier of eight is eight passes at once —
unless a cap queues the rest: `--jobs N` on the build, else this
machine's `plan.jobs` setting (`DEV_PLAN_JOBS`; a value that is not a
positive count is refused at load). `--dry` prints the cap in effect
(`jobs: all ready`, `jobs: 2 (plan.jobs)`, `jobs: 3 (--jobs)`) beside
the ready rows, so the width of the frontier is read before anything
runs. The cap is the machine's, never derived from it: a pass waits on
a provider and the network, not a CPU, so no core count predicts the
right number. Two nodes of one repo run side by side, each in its
worktree, and a node of the repo the driver runs from runs in a
worktree like any other — the driver's tree is never moved. Each child
runs as the driver's own `bin/dev` — the checkout's when the driver
runs from dev's checkout, the installed tree's otherwise — so a pass
runs the code that drove it, whatever `dev` the node repo's PATH would
find. The lock is a `flock` per node under
`$XDG_STATE_HOME/dev/plan-locks` (default `~/.local/state`), so two
drivers on one machine converge: the second reads the node as `running`
and waits. Beside the node locks sits the plan's **tick lock**
(`Plan::IssueLocks`, the same shape keyed by any issue ref, under
`plan-ticks`): every local driver — `--local`, `--watch`, `open` —
holds its plan's for the duration of each pass, so two drivers of one
plan on one machine pass one at a time and never dispatch inside one
another's dispatch-to-listing window; the one waiting says so once
(`waiting for another driver of plans#106 on this machine to end its
pass — \`dev plan watch\` lists it`), and a starting driver sweeps the
tick locks nobody holds as it sweeps the node locks. The lock is the
machine's answer to the stub's `plan-tick-<plan>` group. The third
lock is the pass's, not the driver's: the **repository lock** under
`plan-repos`, one per checkout, which a pass holds for each write it
makes to the checkout's shared `.git` — the fetch and `worktree add`
that stand its worktree, a push's fetch, a rework's base fetch — so
several passes dispatched together on one checkout, of this plan or
any other, never race `refs/remotes/origin/<branch>` into `cannot lock
ref`; a pass waiting on it says so once (`waiting for another pass's
write to the checkout's shared .git — lock <path>`), and it is never
held across the agent's run. `--local`
implies `--watch`: a node finishes inside the
driver, so the loop runs until the tally — and ticks as any watching
driver does, the passes' output streaming on between ticks. A failed
node's run carries the worktree its pass kept, read back from the
checkout once the child exits, and the log of the pass the driver wrote
(below), and the tally names both (`failed: ai-flow#253 (worktree:
<path>, log: <path>)`).
Under either executor `--model` rides on every node of the selection and
wins over a node's own `Model:` line. There is no `--only` or `--until`:
a ref is built as its subtree, or with `--reach` as what it needs.

**The driver is its own process, under `--local` and under `--watch`.**
`dev plan build <ref> --local`, and `dev plan build <ref> --watch` on a
laptop, do not run the loop themselves: each starts the driver as `dev
plan drive <ref> --record <dispatch id> [flags]` — a hidden verb
carrying `build`'s flags, `--paused` (the record's flag written
before the first pass) and `--attended` (a board sits over the driver:
it idles at a lull instead of ending, dev#1232; passed by a local
watcher with a screen, never to a dispatched driver), the one way a
driver starts here (`dev plan build-driver`, its former name, is a
deprecated alias this release: it parses its flags, says so on stderr
and drives nothing; gone the next); `--watch`
passes it `--dispatched`, and the driver sends the nodes to the pools
as the one-pass verb would — in a process group the driver leads, its
stdin the null device, its stdout and stderr the record's `driver.log`
(below), and then watches the record the driver writes. `--watch` reads
the listing for a running driver of the plan first and refuses before
anything is started, so a refusal leaves no record. A sub-plan starts
no driver of its own (plans#139): its leaves are the one driver's to
dispatch, each as `build-node <sub-plan> <node>`, and its state is
derived from theirs. What the command you typed does from there depends on
where it runs. On a terminal, not `--json`, not `--dry`, it sits at
[the board](#the-board) over the record once the driver's first
derivation lands (a check failure ends the driver before one, and the
command prints the log and exits with the driver's status); `q` with a
pass in flight ends the watcher, exit 0, the driver building on — the
one line printed names `dev plan watch <ref>` — and with nothing in
flight ends the driver as `stop` would, its tally printed (see [The
board](#the-board)); Ctrl-C is forwarded to the driver's
group, the driver ends its passes and writes its tally, and the command
prints the tally and exits after it; a driver that finishes under the
board has its tally printed on the terminal the board gave back. Off a terminal, or under `--json`, the
command tails `driver.log` (under `--json`, the stream to stdout and the
log to stderr) to its own output until the driver exits, so a pipe or a
job reads byte for byte what the driver printed, and exits with the
driver's status; Ctrl-C is forwarded there too. A hangup of the
terminal ends the watcher alone: the driver has no terminal to lose.
`dev plan stop <ref> | <dispatch id>` sends the same stop to a detached
driver — the newest build of the ref, or the build by id — waits for its
tally and prints it; on a build whose driver is not running (finished,
or gone without a tally) it says so and exits 1. A stopped local
driver's tally names the nodes whose pass the stop ended under
`stopped`, beside the counts (`tally — built: ai-flow#252 · stopped:
ai-flow#253 (worktree: <path>, log: <path>)`); a stopped dispatched
driver ends nothing — its runs are GitHub's and go on — and its tally
names them under `continuing` (`tally — built: ai-flow#252 · continuing
on GitHub: ai-flow#253`); either record reads as finished — empty when
nothing had been dispatched yet. A stop that lands while
the driver is still checking the plan, before its loop began, is the
refusal `stopped before its first pass — nothing ran`, and the record
has no tally.

**The terminal, under `--local`.** The driver's terminal reads as one
frame. A child's stdout and stderr are its log file — `<n>.log` under
the driver's record, a sub-plan's leaf like any other — which the
driver follows while it waits, and every line lands through
the driver's own UI, as written, one level under the driver's frame
inside a frame titled with the node's ref and title — the child's `dev
up`, its agent stream, its notes, none at column 0 — while the driver's
own lines (the state rows, `dispatched`, the tally) stay at the
driver's depth. The child's lines arrive as it writes them, within the
driver's poll (two seconds), not at its exit; and because the file is
the child's, not a pipe to the driver, a pass whose driver died writes
on to its end. Rows the driver prints wrap
at the terminal's width with a hanging indent at the title column, and a
link moves whole to its own line rather than being cut:

```
┏━━ Building plans#105 (the reach) ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
┃ 🟢 ready       ai-flow#252  Executor port
┃ ⛔ blocked     ai-flow#253  Drive
┃                             ↳ blocked by ai-flow#252 (ready)
┃ ready: ai-flow#252
┃ ✓ dispatched ai-flow#252 of plans#105 — 20261223T101502Z-1f3a
┃ ┏━━ ai-flow#252  Executor port ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
┃ ┃ Building d3mlabs/ai-flow#252 of d3mlabs/plans#105
┃ ┃ ✓ Adding worktree /Users/me/src/github.com/d3mlabs/ai-flow/.git/dev/worktrees/252 on main as ai/252-executor-port
┃ ┃ ✓ dev up in /Users/me/src/github.com/d3mlabs/ai-flow/.git/dev/worktrees/252
┃ ┃ ✓ Agent pass on d3mlabs/ai-flow#252 in /Users/me/src/github.com/d3mlabs/ai-flow/.git/dev/worktrees/252
┃ ┃ ✓ Pushing ai/252-executor-port and opening its PR
┃ ┃ ✓ opened https://github.com/d3mlabs/ai-flow/pull/260 — model claude-fable-5.1, 38 turns
┃ ┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ (4m12s) ━
┃ 🛠️ built       ai-flow#252  Executor port — a port the dispatched and the in-process
┃                             executors implement
┃   ⏳ pending     ai-flow#260  Executor port: the Plan::Executor port —
┃                               https://github.com/d3mlabs/ai-flow/pull/260
┃ 🟢 ready       ai-flow#253  Drive
┃ …
┃ tally — built: ai-flow#252, ai-flow#253
┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ (9m40s) ━
```

A node's open PR is a line of its own under the node's, set in by one
level: the PR's standing in the state column — ⏳ `pending` while its
checks run or GitHub has yet to say whether it merges, 💥 `conflicting`
when its head does not merge into its base (whatever its checks say of
a head about to be rewritten), ❌ `red` when a check failed, ✋
`mergeable` once it can merge, 🧩 `patch` while it carries
`workflows-patch` — then the PR's
`owner/repo#n`, its title, on a 🧩 line the notice `workflow patch
awaits an operator push`, and its page. The line is there in every
state of the node while the PR is open — `built`, `running` a rework
pass on it, `failed` (dev#1366). A merged PR is the node's `done`: no
PR line.

When several passes run together they share one nested frame — titled
with each, `ai-flow#252  Executor port · ai-flow#253 Drive` — and every
line of a pass in it is prefixed with its node, `ai-flow#252 │ ✓ dev up
in …`, so two interleaved streams stay legible; a frame of one pass has
no prefix, its title names the pass. A line the child redraws in place with
a carriage return (a progress bar) shows its last state. `--json` is
unchanged by any of this: the stream on stdout carries no frame, prefix
or wrap, and the children's lines land plain on stderr. That is the
log, and the driver writes it to its record's `driver.log` whatever the
terminal; the command you typed shows [the board](#the-board) over the
record on a terminal, and off one (a pipe, a job) tails the log, byte
for byte.

**Opening a plan.** `dev plan open <ref>` is the front door to [the
board](#the-board) (plans#133, dev#1227): the plan on the terminal, to
inspect and act on by key, with nothing set in motion by the opening. What it starts is
the driver `build` would start, paused — `dev plan drive <ref>
--record <id> --dispatched --watch --paused`, a process of its own with
a record of its own — and what it shows is the board over that record: every node of the ref's subtree with its derived state and
reason, a built node's PR under it, the check findings as `✗` and `i`
sublines, the footer `paused — nothing dispatched until b`. The driver
runs the validity checks as `build` does, and derives every node; a
check failure is a `✗` row on the board, not a refusal — you opened the
plan to read it, and the failure is one of the things to read — and
`b` stays refused while one stands. `--reach` opens what `build --reach`
would drive: the subtree plus what it waits on, across plans. Before
its first pass the driver pulls what it reached into `.cursor/plans/`
— a plan file per node, the plan's own among them — and keeps them
fresh after every pass, so the plan you opened is in your editor too
(*The plan's files*, below).

Opening lifts nothing and claims nothing
([plans#139](https://github.com/d3mlabs/plans/issues/139#key-decisions),
*driving is claiming* — *opening is looking*). `build <ref>` claims the
ref for its identity when nobody drives it and takes the ref's `held`
and `failed` marks off as it starts; `open` does neither, so a plan
`split --apply` left held opens held, its nodes reading `held by its
plan`, and a plan nobody drives opens nobody's. The board derives under
the identity the driver's record names (`plan.driver`, else the `gh`
login), as the pass would, and what the footer opens with says whose
the plan is. **A plan nobody drives**: `no driver — b claims and
drives`, and `b` is `build <ref>`'s act from the board (*The board*,
below) — the identity assigned to the ref and read back, the marks
lifted, the pause lifted, the first pass dispatching. **A plan another
identity drives** opens in **observe mode**: `observing — driver alice,
nothing dispatched here`; every pass derives and draws the plan under
that plan's facts — every row dimmed, the owner's login in its driver
column, the runs the owner's relay dispatched listed by name and drawn
as they move — and starts nothing; `b` is refused naming the owner (``plans#1 is driven by
`alice` ``), while `h`, `r`, `a` and `u` still write to the issues, as
they are issue writes, not the driver's. **A plan this identity drives**
opens `paused — nothing dispatched until b`, and `b` lifts the pause
alone — the plan is already claimed. From the board, `r` on a node
lifts that node's own marks, and `r` on the plan's root — the top row
of its tree, where the hold reads `⏸️ held` — lifts the plan's; `dev
plan resume <ref>` is the same write from the shell, and `dev plan
build <ref>` lifts it and drives. A held plan under `b` derives and
dispatches nothing, and the footer reads `driving`.

The driver picks its executor as `build`'s does (dev#1238). `open
<ref>` dispatches each node `b` frees to its repo's plan workflow, on
the pool `plan.runner` names; `open <ref>
--local` runs them on this machine, in its checkouts, as `build
--local` does — the driver then started `--attended`, idling at a lull
where the dispatched one ends with its tally (the dispatched driver is
never attended: nothing at its lull would end it). Without `--local`
the refusals before anything starts are `build`'s: no pool configured,
and a driver of the ref already running on GitHub. The record's command
reads `dev plan open <ref>` or `dev plan open <ref> --local`.

`q` at an opened plan with nothing in flight ends the driver, as `dev
plan stop` would: nothing was running, nothing is lost, and the tally
is printed. Press `b`, let a pass start, and `q` detaches as on any
build — the driver is `dev plan watch`'s from there. A ref whose
driver is already running on this machine (one you detached from, one
`build --local` started in another terminal) is not opened twice: `open`
re-attaches to that driver's board, as `watch <ref>` does.

`open` draws, and so needs a terminal. Off one — a pipe, a job, an
agent's shell — it refuses before starting anything, exit 1:

```
dev plan open needs a terminal — dev plan graph <ref> prints the plan
```

`graph` is the printing verb, and what an agent reads; `open` carries
no `--local`, `--watch`, `--dry`, `--json` or `--model` — no flag of it
dispatches or prints, that is `build` — and a flag that would is
unknown to it.

**The board.** On a TTY, `build --local`, `build --watch`, `open` and
`watch <ref>` take the alternate screen once the driver's first
derivation is on the record and draw the reach in place — one row per node in
[the graph](#the-graph)'s columns under the row of the plan it belongs
to, the node's driver in the column beside its state (`<login>`, or
`—` for a node nobody drives), a row whose driver is not the record's
identity dimmed — the work another identity does, or nobody's, that
this driver reports and never starts — the footer the driver's execution state (`driving` while a pass is
in flight; `driving — nothing ready: 2 PRs to merge, 1 failed` at a
lull, the counts read from the rows — the `built` nodes awaiting merge,
then the `failed`, the `held`, the `manual`, the `placeholder`, the
`blocked`, in that order, the zero counts left out, a plan counted
through its nodes, never beside them; a `ready` row another identity
drives holds no lull off, since this driver will not start it; or `paused — nothing dispatched
until b` while its flag is set), the tally as the footer once it lands
— and give the screen back when the driver ends, the tally then
printed on the terminal. The lull is where an attended driver waits
(dev#1232; *Driving a plan*): nothing moves until a mark readies a
node, or `q` ends it.

The board is a view on the store (plans#135), in three parts that a
fourth hosts. **The model** is `Plan::BoardModel`: the plan's pulled
files (*The plan's files*, below) read through `Plan::LocalStore` by
the same `GraphReader`, derived by the same `Derivation` the driver's
pass derives with, the latest run of each node read from the build
records beside it and the `paused` flag from the driver's record — one
row per member of the build and one per plan a member belongs to, each
the node as the store read it with the state and reason derived over
the reach, the same facts and the same answer the driver's pass
reports. The board reads GitHub for nothing: the driver's reads are
the only ones, and the model is replaced whole each time a pass
refreshes the files; between passes one thing alone changes it, the
readback of an act the board itself wrote (below). **The view** is the
`Plan::BoardView` port — show a `Plan::Frame`, answer a key, open a
page, say how big it is — whose terminal adapter
(`Plan::TerminalBoardView`, over `Screen` and `BoardRenderer`) draws
the frame as lines and keeps nothing: no focus, no fold, no scroll, no
row. **The presenter** is `Plan::BoardPresenter`: it owns where the
operator is (`Plan::Board` — the folds, the cursor and the scroll,
keyed by ref so a redraw never moves them — and which of the three
screens is up), every key's rule, and the `Plan::Frame` it computes
whole (`FrameComposer`) and shows in the same call that changed the
model or the position — a frame per refresh, per tick and per key,
never per event. The acts are `Plan::BoardActs`, the one application
service behind `dev plan hold`/`resume` and the board's keys (below).
**The host** is `Plan::BoardSession`: it tails the one driver's
stream — one per tree (plans#139): a sub-plan's leaves are rows on
the same stream, their logs and run records under the same record —
into the presenter, watches the pulled files and
has the presenter derive its model again when they moved, ticks it,
hands it the key the view read, and returns the outcome; every rule is
the presenter's, every line drawn the view's. The stream feeds the
board what the files do not carry: the `check` findings and the
`tally`. A record whose driver predates the pulled
files has no file to derive from; its board draws the stream's `state`
events as rows, as the board did before the files were the model.

The rows are the containment tree, and each plan the board follows is
a row at the top of its tree (plans#135, dev#1282): the ref's own
plan, and under `--reach` each plan the blockers led into, its nodes
under it rather than flat among the ref's. A plan's row — the root's
or a sub-plan's, an issue with sub-issues (`Node#plan?`) — reads
`N of M` (its nodes that let a dependent proceed over its nodes, a
built node counted only when its PR can merge), carries its own state,
reason and findings, and folds: open at the top of a tree and shut
beneath one until the operator folds it, by `→`, `←`, Space or Enter;
its children indent under it in topological order. The plan's own
hold is a row, one `r` away. The title line names the driver — its
status and dispatch id, `running · 20261223T101502Z-1f3a` — and no
ref: with several top rows one ref describes none of them, and the
row it would duplicate already carries it. A sub-plan's row links no
run — it has none; its nodes derive from the files as every row does,
and its state from theirs. A node's open PR
is a row of its own under the node, indented as a plan's children
are: the PR's standing in the state column (⏳ `pending` while checks
run or mergeability is not yet computed, 💥 `conflicting` when its
head does not merge into its base, whatever its checks say, ❌ `red`
when a check failed, ✋ `mergeable` once it can merge — the table
dev#1180 fixed, the conflict a standing of its own since plans#128 —
🧩 `patch` while it carries `workflows-patch`, with the notice
`workflow patch awaits an operator push`), then the PR's
`owner/repo#n`, title and page. The row stays while the PR is open,
whatever the node's state (dev#1366): under a `built` node, under one
`running` a rework pass on it, under a `failed` one whose pass did
not mend it, under an `unmarked` one whose mark the store has yet to
show — the row is a fact of the PR, the state a fact of the pass; a
merged PR has no row, the node reads `done`. A 💥 or ❌ row is what
`x` reworks (below).
The check findings the driver wrote as `check` events (`graph --check`'s,
said before its first pass) are sublines under their rows — `✗` a
failure, `i` a notice, each cut to the width — a finding about the plan
on its root's row, one about the graph (a cycle) under the title, and
the title ends `· N findings (M failures)` while any stand; a failure
refuses the build, so the `✗` rows say where (plans#133: findings are
rows, not a pane). `↑`/`↓` move the cursor; Enter on a leaf opens its
details (below), Enter on a PR row opens the PR — on a 🧩 row the
comment holding its patch — Enter on a plan's row folds it; `o` opens
the row's page in the browser — the issue on a node's or a plan's row,
the PR on a PR's row (`←` on a PR row goes to its node, on a node to
its plan's row) — and `q` leaves, by what is in flight (dev#1227):
with a pass under way it detaches — the command exits (0), the driver
keeps building in its own process, and the one line printed says how to
come back — `dev plan watch <ref>` re-attaches, `dev plan stop <ref>`
ends it; with nothing in flight (a driver opened paused, one between
passes with nothing dispatched, or an attended driver idling at a lull)
it ends the driver as `dev plan stop`
would — the footer reads `stopping the driver — nothing in flight; its
tally follows`, the keys wait, the board is given back once the tally
lands and the tally is printed on the terminal. Nothing was running, so
nothing is lost, and a driver nobody is building through does not
outlive its board; `dev plan watch` then lists the build as finished
with its tally's counts. The same rule holds on every board — `build --local`'s,
`build --watch`'s, `watch <ref>`'s, `open`'s — and a board over a build
already over, or a driver already gone, has nothing to stop: `q`
leaves. Ctrl-C at the board is the driver's: forwarded to it,
the passes end, the tally lands as the footer and then on the terminal,
and the command exits. A board taller than the screen scrolls to keep
the cursor in view, a row's reason and finding lines with it; the fold
state and the cursor are keyed by ref, so a redraw never moves them.

The board acts (dev#1226) through `Plan::BoardActs`, the one
application service behind `dev plan hold`, `dev plan resume` and the
keys (dev#1278): each act is a write, a readback and the verdict the
readback gives, to the two things the board holds — the store, for the
label writes, and the driver's record, for its flag — never through
the driver. `h` puts `held` on the focused row's issue, `r` takes
`held` and `failed` off it, whichever it carries — on a node's row the
node's marks, on a plan's row the plan's; each write is judged by the
labels GitHub answers with, and the footer says what it came to (`held
demo#10`, `resumed plans#1 — lifted held`) until the next key — a write
GitHub refuses is that footer line, never a crash, and no row changes.
A written act shows its consequence as the key lifts (dev#1281):
`BoardActs` applies its readback to the board's model in the same call
— the labels GitHub answered are put on the node and every row is
derived again over them — and the presenter shows the frame, so `h`
reads `held` and its dependents `blocked by … (held)` before the key is
released, and `r` the state the node derives to — `ready`, or `blocked
by …` — never what the key asked. `a` **hands** the focused row's
issue to the agent (plans#139, dev#1299): `d3mlabs-buildhost`, the
org's build user, is added to its assignees — a node's or a plan's,
the hold untouched: `r` lifts that, and each is an event the pool's
relay ticks on — the assignees read back, the footer ``handed plans#1
to `d3mlabs-buildhost` `` (or ``plans#1 is already handed to
`d3mlabs-buildhost` ``), the rows deriving their driver again. `u`
**releases** it: the driving identity among the issue's own assignees
is removed, so a node inherits its parent's driver again and a root
becomes nobody's — ``released demo#10 from `jp` ``, or `demo#10 has no
driver of its own to release` when the row's driver is inherited; a
readback that does not show the write is the footer's refusal. Both
read the assignees off the pulled files, so a board over a record from
before the files says ``cannot assign — no plan files to read plans#1's
assignees from; `f` refreshes them`` (`cannot release …` for `u`,
``cannot build — no plan files to read plans#1's driver from …`` for
`b`). `b` **drives**: on a plan nobody
drives it is `build <ref>`'s claim — the driver's identity assigned to
the plan and read back (``driving plans#1 — claimed for `jp` and lifted
held``), another relay's claim that landed first reading back as theirs
— then the marks lifted, then the record's `paused` flag lifted; on a
plan another identity drives it is refused naming them (``plans#1 is
driven by `alice` ``), and on a plan this identity already drives it
lifts the pause alone, the footer reading the flag as the record read
it back. `p` sets the `paused` flag. `b` while a failure finding stands
is refused (`cannot build — 2 failures, ✗ rows`), and over a record from
before the identity was written it says it has nothing to claim with.
Every written act also touches the record's
`wake`, an empty file whose mtime the waiting driver reads every
second: its next pass is at once, and it reads the same facts the
board already shows. `f` touches the wake alone — the driver passes
again and refreshes the files, nothing else changes. `x` asks a
rework of the focused node's 💥 `conflicting` or ❌ `red` PR
(plans#128, dev#1335) — on the node's own row or on its PR row, a
sub-plan's node like any leaf (plans#139): the `rework` label is put on
the node as `h` puts `held`, read back, the driver woken, and the
footer says what it came to — `rework asked for ai-flow#253 — the row
follows at the driver's next pass`, `a rework of ai-flow#253 is already
asked`, or the refusal (`ai-flow#252 has a PR whose standing is
mergeable, not conflicting or red — nothing to rework`, `plans#106 has
no open PR to rework`, a store that would not answer). The row reads
🔁 `rework asked` from the readback in the same frame, ⏳ `running`
from the run record once a driver dispatches the rework, and the PR's
standing from GitHub after (*A conflicting or red PR*, above). Over a
driver that ended the label is written all the same: it waits on the
node for whichever driver next derives it. The keys line names what
the focused row and the driver answer: `h` on a row that is not held,
`r` on a `held` or `failed` one, `a` and `u` on any node or plan row,
nothing of the kind on a PR row; `x` on a node whose PR is 💥 or ❌ and
on that PR row, whatever the driver's status; `p` while a running
driver drives, `b` while it is paused, `f` while it runs, none of the
three once the driver ended; always `↑↓ ⏎ ←→ o q`.

```
running · 20261223T101502Z-1f3a · 2 findings (1 failure)
  ▾ ⏳ running     plans#105    Runner verbs — 1 of 3
      🛠️ built       ai-flow#252  Executor port
        ✋ mergeable   ai-flow#260  Executor port: the Plan::Executor port — https://github.com/d3mlabs/ai-flow/pull/260
❯   ▾ ⏳ running     plans#106    Drive a plan — 0 of 3
        🛠️ built       ai-flow#253  Drive
          ❌ red         ai-flow#261  Drive: the orchestrator's loop — https://github.com/d3mlabs/ai-flow/pull/261
        ⏳ running     ai-flow#254  Tally — local:20261223T101631Z-0b4e
        ⛔ blocked     ai-flow#255  Resume
                                    ↳ blocked by d3mlabs/ai-flow#253 (built, PR checks failed — https://github.com/d3mlabs/ai-flow/pull/261)
                                    ✗ depends on ai-flow#9, which is not a node of the plan
      ⛔ blocked     ai-flow#256  Docs
                                  ↳ blocked by d3mlabs/plans#106 (running)
                                  i is opaque (no `### Scope` subsections) — no contract to check

driving
↑↓ move · ⏎ fold · ← → fold · h hold · a assign · u release · p pause · f refresh · o open link · q detach
```

**The details view.** Enter on a leaf opens the node whole, a third
screen beside the board and the log: its state and reason, its plan,
its PR with the standing the board shows and the facts under it
(`mergeable: … · checks: … · workflows patch: …`; a merged PR its link
alone), its last pass as the run record holds it — status, outcome,
exit status, the run's `local:<id>`, when it was dispatched and ended,
its log and its worktree — the one the pass works in while it runs, the
kept one after a failure, `none — removed by the pass` after a PR or a
closure; the run's page when the run is GitHub's — the marks the node
carries (`marks: held, rework` — `held`, `failed` and the hand's
`rework` ask, in that order; `none` without), and its findings in
full, each wrapped under its label rather than cut. `l`
opens the pass log following the file (Esc back to the details) — or,
when the run is GitHub's, a dispatched driver's node having no log
here, the run's page; `o` opens the issue and `O` the PR (the footer
says `has no PR` when there is none); Esc returns to the board; `q`
detaches from any screen.

```
ai-flow#254  Tally
state:     ⏳ running
plan:      plans#106
pr:        none
run:       running · local:20261223T101631Z-0b4e
           dispatched 2026-12-23T10:16:31Z
log:       /Users/me/.local/state/dev/plan-builds/20261223T101502Z-7c21/254.log
worktree:  /Users/me/src/github.com/d3mlabs/ai-flow/.git/dev/worktrees/254
marks:     none
findings:  none

l log · o open issue · esc back · q detach
```

`--json` never draws the board (its stdout is the stream), nor does
`--dry`; a build in a job has no TTY and prints the log. The board
renders what it reads from the pulled plan files, the run records and
`stream.ndjson`, and nothing else — a fact the terminal shows is a fact
the driver left on this machine, never a read of GitHub, and nothing
the driver prints is a fact a watcher cannot reproduce from what it
left.

**The record.** Every driver started on this machine — the local one
you start, the dispatched one `--watch` starts, the paused one `open`
starts; one per tree, since a sub-plan starts none — writes
`$XDG_STATE_HOME/dev/plan-builds/<dispatch id>/` (default
`~/.local/state/dev/plan-builds/…`, `DEV_PLAN_BUILDS_DIR` to move it):
`driver.json` (the ref, the driver's pid, its command line, when it
started, the checkout it ran from, `attended` — whether a board
sits over it, so it idles at a lull rather than ending; a record from
before the field reads as unattended — `local` — whether it runs
its passes on this machine rather than dispatching them; a record from
before the field reads it off its command — and `rework`, the rework
rule a local driver derives by, its `cap` and the `identity` its passes
commit for; null on a dispatched driver's and on a record from before
the field — and `identity`, the login the driver drives as
(`plan.driver`, else the token's), which the board derives under and
`b` claims for; a record from before it reads nil, and `b` over one
says it has nothing to claim with),
`stream.ndjson` (its own `--json`
stream, every event, appended as emitted), `driver.log` (the driver's
own stdout and stderr — the log above, as the watcher that started it
placed them), and per pass `<node number>.log` — the child's stdout and
stderr as the driver drained them, the file the failed-pass tally line
names — and `<node number>.json`, the pass's run record; and, while the
driver is paused, `paused` — the flag, an empty file another process
sets and lifts, read by the driver before every pass starts anything
(*Driving a plan*); and, once a board has acted on it, `wake` — an
empty file whose mtime is the one fact: touched by every act a board
writes and by its `f`, read every second by the driver waiting between
passes, which passes again at once when it moved; nothing is ever
written into it, and a driver from before it never reads it. A hand's
rework is no file of the record's: it is the `rework` label on the node
(*A conflicting or red PR*), and a `rework/` directory a record from
dev#1334 still holds is read by nothing. A sub-plan's leaves log and
record under the one driver's record — there is no second; a driver in
a job on GitHub writes nothing. The record is not the build: delete any
record
freely once its tally is in (the last line of its stream) — nothing
reads it back but `dev plan watch`, `dev plan stop`, the board and the
run-record read below; a record deleted while its driver runs costs
that board and those reads, nothing else. Records are pruned for you:
every local driver, as it starts, removes each record whose driver has
finished (its tally is in) or is abandoned (its pid is gone) and whose
newest file is older than the cache TTL — `Dev::CacheTtl::DEFAULT`,
seven days, the span `dev cache gc` judges an unused tree by; there is
no setting and no verb for it. A running record is never removed,
whatever its age. The same start removes every lock file no process
holds under the three lock directories beside the records: the node
locks under `$XDG_STATE_HOME/dev/plan-locks` (one per node, held for
its pass's life), the tick locks under `plan-ticks` (one per plan, held
for one pass of a local driver) and the repository locks under
`plan-repos` (one per checkout, `<owner>--<repo>.lock`, held by a pass
for each write it makes to that checkout's shared `.git` — the base
fetch and `worktree add` that stand its worktree, the push's fetch, a
rework's base fetch — so passes of any plans standing up together on
one checkout never race `refs/remotes/origin/<branch>`; a pass waiting
on it says so on its log line, naming the path). Each is taken
non-blocking and removed only under the lock the sweep got, so a lock
a driver or a pass holds stays. `dev plan watch` shows each record's age — since
its last write — and says *next build removes it* on the ones the next
start sweeps, so a failed pass's log is announced before it goes; the
kept worktree, not the record, is the durable trace of a failure.

**The plan's files.** The record keeps the runs, the stream and the
wake; the plan itself the driver leaves in the checkout's
`.cursor/plans/`, as pulled plan files (plans#137). Every driver on
this machine — `open`'s, `build --local`'s, `build --watch`'s — writes,
before its first pass, one file for every node its walk reached: the
plan's own, its sub-plans' and every node under them, and the blockers
outside the plan in whatever repo, named as `pull` names them
(`gh-<n>-<slug>.plan.md`; `gh-<repo>-<n>-<slug>.plan.md` for another
repo's). Each is the file `dev plan pull <ref>` would write — header,
`store:` block, body, a split plan's sub-issues render — from what the
driver read, never a second read of GitHub. After every pass the
driver rewrites each reached file's `store:` block from what that pass
read, `read_at` advancing, so the directory reads as the plan as of
the last pass through `Dev::Plan::LocalStore`. A file whose body you
edited keeps that body and its `synced_at` — they are the sync
guard's, and `push` publishes them — and takes the header alone; a
clean one takes the issue's body and sync point too, as a pull would.
The session comment and frontmatter an editor adds ride through
either way. `--dry` writes nothing. The same start that prunes records
removes the plan files a driver left and nobody edited — `read_at`
older than the cache TTL, body the issue's as last read — and nothing
else: a file you edited, one `new` or `link` wrote without a `store:`
block, one whose sync point's record is gone, and one not linked to an
issue all stay.

**The run record.** The driver — never the `build-node` child — writes
`<node number>.json` (schema `dev-plan-run/1`) when it dispatches a
pass (`status: in_progress`, the child's pid, when dispatched; a pass
queued under `--concurrency` is `queued` until its turn) and again when
the pass ends (`status: completed`, its `outcome` — `success`,
`failure`, `busy` — the exit status, when it ended, and the worktree a
failed pass kept). It is the local counterpart of a GitHub run, and it
is what answers "what became of that pass" once the driver is gone:
`dev plan graph`, the board and any driver on the machine asked about a
node none of their own passes ran read the newest run record of any
build dir here, so a sub-plan's leaf whose pass failed under an earlier
driver reads ❌ on the parent's graph — and still does after
a restart. Memory wins over records (a driver's own pass is the run it
holds), and records are never read from GitHub: a dispatched pass's
record is its GitHub run. A pass holds its node's lock itself — the
driver hands the pass the lock's descriptor, `DEV_PLAN_LOCK_FD` naming
it, and the pass keeps it from its own children — so a driver that
dies leaves its passes running under their locks: a run record still
`in_progress` whose driver's pid is gone reads as `running` while the
pass holds the lock, said once as `{{!}} ai-flow#231: its pass under
~/.local/state/dev/plan-builds/20261222T080311Z-c1f0 outlived its driver
— the driver of build 20261222T080311Z-c1f0 (pid 4242) is gone; the
pass (pid 4251) holds the node until it ends, and what it leaves on
GitHub is then the node's state`; no driver starts the node again
meanwhile. Once the lock is free the record is *abandoned*: nothing
reads a run from it, the node derives from what GitHub shows — `built`
on the PR the pass left, `ready` when it left nothing — and the surface
that read it says which build dir left it — `{{!}} ai-flow#231: its
pass under ~/.local/state/dev/plan-builds/20261222T080311Z-c1f0 was
abandoned — the driver of build 20261222T080311Z-c1f0 (pid 4242) is
gone before it ended; no run read from it`.

```json
{
  "schema": "dev-plan-run/1",
  "ref": "d3mlabs/ai-flow#253",
  "dispatch_id": "20261223T101631Z-0b4e",
  "status": "completed",
  "outcome": "failure",
  "exit_status": 1,
  "pid": 48213,
  "dispatched_at": "2026-12-23T10:16:31Z",
  "ended_at": "2026-12-23T10:41:07Z",
  "worktree": "/Users/me/src/github.com/d3mlabs/ai-flow/.git/dev/worktrees/253",
  "log": "/Users/me/.local/state/dev/plan-builds/20261223T101502Z-7c21/253.log"
}
```

```
dev plan watch                       # this machine's builds, newest first
dev plan watch 105                   # the board of plans#105's newest build
dev plan watch 20261223T101502Z-1f3a # the board of one build, by its dispatch id
dev plan stop 105                    # stop plans#105's newest build, print its tally
dev plan stop 20261223T101502Z-1f3a  # stop one build, by its dispatch id
```

```
┏━━ Builds on this machine ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
┃ plans#105  2026-12-23 11:15  running (succeeded 1)  — 20261223T101502Z-1f3a  2m ago
┃ plans#106  2026-12-23 11:15  running (succeeded 1 · running 1)  — 20261223T101502Z-7c21  0m ago
┃ plans#104  2026-12-22 17:40  finished (built 4 · failed 1)  — 20261222T164002Z-3e9d  17h ago
┃ plans#95   2026-12-22 09:03  abandoned (last event 2026-12-22 09:41 · failed 1 · abandoned 1)  — 20261222T080311Z-c1f0  1d ago
┃ plans#93   2026-12-14 15:12  finished (built 3)  — 20261214T141200Z-9e0b  8d ago — next build removes it
┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
```

A build is `running` while its driver's pid is alive and no tally has
landed — a detached driver is one — `paused` when such a driver's
record carries the flag (it derives and reports each pass and
dispatches nothing until the flag lifts), `finished` once a tally has
landed, with its counts, and `abandoned` when the driver is gone
without one, with the time of its last event. A running or abandoned build also counts its
passes as their run records stand, in dispatch order (`succeeded`,
`failed`, `busy`, `queued`, `running`; a pass an abandoned driver left
in flight is `abandoned`); a build that dispatched nothing yet shows
its status alone. The row ends with the record's age — how long since
its newest file was written — and, on a finished or abandoned record
older than the cache TTL, *next build removes it*: the next local
driver to start sweeps it (see *The record*). `watch <ref>` opens the board of the ref's
newest record (a detached driver's board re-attached, or a finished
one's, tally as footer); `watch <id>` a build by id; both need a
terminal, `q` leaves either — the driver, if running, builds on while a
pass is in flight and is ended, its tally printed, when nothing is — and
`q` on a finished build says nothing. `dev plan watch <ref>` is the
line a detach prints. `stop <ref>` and `stop <id>` name a build the
same way and end its driver; on a `finished` or `abandoned` build they
say `no driver of <ref> is running — build <id> is finished` and exit 1.

**The stream.** `--json` prints NDJSON on stdout, nothing else there (the
frame, spins and notes go to stderr). Every line carries `schema`
(`dev-plan-build/1`) and `event`:

```json
{"schema":"dev-plan-build/1","event":"check","plan":"d3mlabs/plans#95","level":"notice","ref":"d3mlabs/ai-flow#253","message":"…"}
{"schema":"dev-plan-build/1","event":"state","ref":"d3mlabs/ai-flow#252","plan":"d3mlabs/plans#105","title":"Executor port","state":"ready","glyph":"🟢","reason":null,"pr":null,"pull_request":null,"run":null,"external":true,"sub_plan":false,"nodes":0,"marks":[],"rework_requested":false,"rework":null,"driver":"jp"}
{"schema":"dev-plan-build/1","event":"state","ref":"d3mlabs/ai-flow#254","plan":"d3mlabs/plans#105","title":"Tally","state":"ready","glyph":"🟢","reason":null,"pr":null,"pull_request":null,"run":null,"external":true,"sub_plan":false,"nodes":0,"marks":[],"rework_requested":false,"rework":null,"driver":"alice"}
{"schema":"dev-plan-build/1","event":"dispatch","ref":"d3mlabs/ai-flow#252","plan":"d3mlabs/plans#105","id":"20261221T134737Z-aa49","driver_run":null,"run":"https://github.com/d3mlabs/ai-flow/actions/runs/1234","bases":[],"dry":false}
{"schema":"dev-plan-build/1","event":"state","ref":"d3mlabs/ai-flow#252","plan":"d3mlabs/plans#105","title":"Executor port","state":"queued","glyph":"🕒","reason":null,"pr":null,"pull_request":null,"run":"https://github.com/d3mlabs/ai-flow/actions/runs/1234","external":true,"sub_plan":false,"nodes":0,"marks":[],"rework_requested":false,"rework":null,"driver":"jp"}
{"schema":"dev-plan-build/1","event":"state","ref":"d3mlabs/ai-flow#252","plan":"d3mlabs/plans#105","title":"Executor port","state":"built","glyph":"🛠️","reason":null,"pr":"https://github.com/d3mlabs/ai-flow/pull/260","pull_request":{"ref":"d3mlabs/ai-flow#260","url":"https://github.com/d3mlabs/ai-flow/pull/260","head":"ai/252-executor-port","title":"Executor port: the Plan::Executor port","mergeable":"mergeable","checks":"pending","workflows_patch":false,"patch_comment":null,"standing":"pending","glyph":"⏳"},"run":null,"external":true,"sub_plan":false,"nodes":0,"marks":[],"rework_requested":false,"rework":null,"driver":"jp"}
{"schema":"dev-plan-build/1","event":"pause","plan":"d3mlabs/plans#95","paused":true}
{"schema":"dev-plan-build/1","event":"rework","ref":"d3mlabs/ai-flow#252","plan":"d3mlabs/plans#105","dropped":true,"pr":"https://github.com/d3mlabs/ai-flow/pull/260","standing":"mergeable"}
{"schema":"dev-plan-build/1","event":"tally","plan":"d3mlabs/plans#95","built":["d3mlabs/ai-flow#231"],"failed":["d3mlabs/ai-flow#253"],"busy":[],"held":[],"driven_by":["d3mlabs/ai-flow#254"],"not_planned":[],"manual":[],"stopped":[],"worktrees":{"d3mlabs/ai-flow#253":"/Users/me/src/github.com/d3mlabs/ai-flow/.git/dev/worktrees/253"},"logs":{"d3mlabs/ai-flow#253":"/Users/me/.local/state/dev/plan-builds/20261221T134737Z-aa49/253.log"}}
```

`check` is one finding of the validity rules, before anything runs (a
failure ends the verb: `ChecksFailedError`) — the board keeps them by
`ref` under the scope's `plan`, a consecutive run of them from one scope
replacing that scope's set whole, and draws them under their rows;
`state` is one node's
derived state on one pass, every node of the reach including a
sub-plan's descendants, each with its `plan`, the state's `glyph`
(the one [the graph](#the-graph) prints — a surface prints it, never
translates the word), `nodes`, a sub-plan's node count (0 on a leaf),
`driver`, the login of the identity that drives the node — read from
its assignees and its ancestors', null when nobody does — so the
stream says whose each node is: a ready leaf reads `ready` whoever
drives it, and a reader tells the driver's own from another's by
`driver` alone (the `ai-flow#254` line above is alice's, reported and
never started by this driver), and — on a
`built` node — its open PR as `pull_request`: the
PR's `ref` (`owner/repo#n`), `url`, `head`, `title`, the `mergeable`
(`mergeable` / `conflicting` / `unknown`) and `checks` (`pending` /
`success` / `failure` / `none`) GitHub read, `workflows_patch` (true
while the PR carries the `workflows-patch` label) with `patch_comment`
(the comment holding the patch, null without one), and the `standing`
they make (`patch` / `pending` / `conflicting` / `red` / `mergeable`,
in the order they are tested — a conflicting PR with red checks is
`conflicting`) with its `glyph` — null on
every other node, `pr` keeping the URL as before — and `marks`, the
labels the node carries among `held`, `failed` and `rework`, in that
order, with `rework_requested`, whether the hand's `rework` label is
among them (true from the ask until the pass that dispatches or drops
it lifts the label — a `rework` state it derives reads `rework asked`
as its `reason`), and `rework`, the rule's verdict on a built node's
💥/❌ PR — `outcome` (`due`: the node is `rework`; `spent`: the cap is;
`taken`: another's commit heads the branch), `passes` spent so far,
the `cap`, and `author` (who took it, null otherwise) — null on every
other node, on a node the label derives, and on every node of a driver
without the rule (a dispatched one). The
`pull_request` object also carries `head_commit` (`author`, the login
or name; `pass`, whether dev committed it as that driver's pass) and the
count read off the PR under `rework` (`passes`, `spent`, `comment_id`,
`comment_url`), both null on a PR that is not open and 💥/❌ — the
facts are read for those alone; `dispatch` is one run
started, with the dispatch `id`, the driver's own run URL when it has
one (a driver on GitHub) and the run the executor answered (the run's
page when dispatched, `local:<id>` under `--local`), followed by one
more `state` for that node as its run now is — `running` under
`--local`, `queued` or `running` when dispatched — so a node's last
`state` never reads `ready` while its pass is in flight (a surface
renders the last `state`, and infers nothing from a `dispatch`);
`wait` is the driver holding still until `until` (UTC, to the second)
for `reason` — GitHub's rate limit spent — with no node's `ref`: the
next `state` is the pass after the hold; `pause` is the driver's
`paused` flag as the pass read it (`"paused":true` — that pass and
every pass until the next `pause` derive and report and start nothing;
`false` — the ready nodes dispatch), said only when the value changes,
a driver driving until it says otherwise, with no node's `ref`;
`rework` is a hand's `rework` label the driver lifted undispatched
(`dropped` true) — the node's PR became a base, merged or went between
the ask and the pass, so there is nothing to rework — with the node's
`ref` and `plan`, the open PR's `pr` and `standing` (null once it
merged or without one), said before the pass's `state` events so the
rows already read without the ask (the terminal line reads `rework
of ai-flow#252 dropped — its PR is mergeable — <pr url>`); an ask
the pass dispatches is said as its `dispatch`, the pass being `dev plan
build-node … --rework`, the label lifted before it; `tally` closes the stream
with the refs that ended built, failed, busy,
held, driven by another identity or nobody (`driven_by`: the ready
leaves under this driver's scope whose driver is not its identity —
the work it left to them; the empty row reads *nothing
built, failed, busy, held, driven by, not planned or manual*), not
planned or manual, under `stopped` the refs whose pass a stop
ended (empty on a build that ran to its end; a reader of an older
stream treats the key as absent), under `worktrees` and `logs` the
worktree each failed or stopped pass kept on this machine and the log
the driver wrote of it, by ref (the terminal line reads `failed:
ai-flow#253 (worktree: <path>, log: <path>)`), and — only on a driver
that ended on an error it did not expect — the error's message under
`error` (the line ends `— error: <message>`). `--dry` emits the same
events with `"dry":true` on each dispatch and `run` null, and no second
`state` after it: nothing started, so there is no run to say.

**The read budget.** GitHub prices a GraphQL query by the pages it
declares, not the data it returns: the requests its connections would
take were every page full, summed down the nesting (a connection under
fifty nodes is fifty requests, whatever its `first:`), divided by a
hundred and rounded, one point the least, against the login's 5,000 an
hour. A plan read is the root's connections plus a page of sub-issues
each carrying its own, so the sub-issue page multiplies everything
beneath it, and a connection nested under it (a PR's labels) multiplies
again. The plan query's pages are sized to the org's plans, and a
`first:` is a page, never a cap — a connection that overflows its page
is read on by cursor until `hasNextPage` is false, so a plan of any
size reads and only the price moves: `subIssues(first: 50)`,
`closedByPullRequestsReferences(first: 2)`, a PR's `labels(first: 3)`,
the three constants `SUB_ISSUES_PAGE`, `PULL_REQUESTS_PAGE` and
`PULL_REQUEST_LABELS_PAGE` together in `Dev::Plan::GitHubStore`, from
the distribution measured on 2026-12-28 over the last hundred issues
and PRs of plans, dev and ai-flow: sub-issue counts above zero of plans
53, 30, 29, 26, 26, 24, 18, 18, 15, 15, 9, 9, dev 7, ai-flow 1 (fifty
holds every plan but plans#50's 53, which reads one more page); closing
PRs per issue at most 1 in plans, 2 in dev (one issue in a hundred), 1
in ai-flow; labels per PR none but three ai-flow PRs with 2. So a plan
costs 4 points (50 × 8 requests per node + the root's 9 = 409) and a
leaf read — a blocker nothing has listed, read without the sub-issue
page — 1, where the unsized query cost 44; a pass's `budget` event says
what the pass spent. A built node's open 💥/❌ PR costs 1 point more
per pass — `REWORK_QUERY`, the head commit and the PR's last hundred
comments for the rework count, sent for those PRs alone. Two queries
measure it again. The distribution,
per repo:

```sh
for repo in plans dev ai-flow; do
  gh api graphql -F owner=d3mlabs -F name="$repo" -f query='
    query($owner: String!, $name: String!) {
      repository(owner: $owner, name: $name) {
        issues(last: 100) { nodes {
          subIssuesSummary { total }
          closedByPullRequestsReferences(first: 1, includeClosedPrs: true) { totalCount }
        } }
        pullRequests(last: 100) { nodes { labels(first: 1) { totalCount } } }
      }
    }' --jq "\"$repo: sub-issues \" + ([.data.repository.issues.nodes[].subIssuesSummary.total | select(. > 0)] | sort | reverse | map(tostring) | join(\" \"))
      + \" · closing PRs per issue, most: \" + ([.data.repository.issues.nodes[].closedByPullRequestsReferences.totalCount] | max | tostring)
      + \" · labels per PR, most: \" + ([.data.repository.pullRequests.nodes[].labels.totalCount] | max | tostring)"
done
```

And the plan query's price on a real plan, with `rateLimit { cost }` in
its answer — `bin/record-plan-queries.rb` sends the store's own
`PLAN_QUERY`, `LEAF_QUERY`, `SUB_ISSUES_QUERY` and `REWORK_QUERY`
through `gh api graphql`, prints each cost, and keeps what GitHub
answered, verbatim, as
`test/fixtures/plan/{plan,leaf,sub_issues_page,rework}.json` — the
recorded responses the cost test pins (`--plan`, `--leaf`,
`--overflow` and `--rework` name other refs; the overflow plan must
exceed the sub-issue page, the rework ref is an issue whose PR a pass
committed on; `--only plan,rework` records some kinds alone). Run them
when a pass's `budget` cost climbs for a plan
that has not grown (a connection grew past its page somewhere, and every
pass pays the follow), when a new repo joins the org's plans (its shape
is unmeasured), or when a plan larger than the sub-issue page is the
rule rather than plans#50 alone. What changes: the three constants, with
the measurement that moved them in the comment beside them, and the
cost test — `PLAN_COST`, `LEAF_COST` and `REWORK_COST` in
`test/dev/plan/github_store_test.rb`
against the fixtures recorded again, since the test asserts the cost
GitHub reported for the recorded response, never a number nobody
measured.

The code is `Dev::Plan::Orchestrator` over the `Plan::Executor` port
(`dispatch`, `status`, `runnable?`, `in_flight?`, `wait`, `stop`), with
`ActionsExecutor` (over `Lifecycle::WorkflowRuns` and `Plan::GithubRuns`)
and `InProcessExecutor` as its adapters and `BuildEvent` as the stream;
the orchestrator's tests run against a fake executor, so an adapter that
keeps the port's rule — a node in flight is never started twice — passes
them unchanged, and `ActionsExecutor`'s run against a fake GitHub. An
interrupt reaching the orchestrator's loop is the stop path: it asks
the executor to `stop` — the in-process one interrupts each pass and
drains it, drops the queued, and answers the nodes it ended; the
dispatched one answers none, a run on GitHub being GitHub's — and ends
on the tally. `Plan::DriverProcess` is the driver as the watcher holds
it (spawn into its own group, interrupt, exit status) and
`Plan::DriverWatcher` the watcher: board, log tail or stream tail over
`Plan::BoardSession` — the host of `Plan::BoardPresenter`, its
`Plan::BoardModel` and the `Plan::BoardView` it draws through (*The
board*) — with Ctrl-C trapped and forwarded for its
duration. `Plan::CommandLine` is the `gh`/`git` capture wrapper the
stores use; it is not the executor. The driver's identity is
`Plan::DriverIdentity` (`resolve(declared:) { token login }`, `among`,
`machine?`), the requester `Plan::Requester`, the claim and the board's
hands `Plan::BoardActs` over `Plan::Issues#assign`/`#unassign`, the
tick lock `Plan::IssueLocks`.

The orchestrator's two operations are the relays' contract
([plans#121](https://github.com/d3mlabs/plans/issues/121#tldr)).
`reconcile(plan)` is one pass over a plan: `graph --check`'s rules over
the reach, each finding said as a `check` event before the pass's
states — the run's findings replace the last pass's on the stream
whole — then every node derived, every ready leaf this identity drives
dispatched, the `Pass` answered with its `states` and `checks`; a plan
with a check failure is derived and said and starts nothing
(`Pass#buildable?`). `dev plan build --watch`'s loop body is
`reconcile` and nothing else derives. `handle(event)` is the same pass
told where to look: a `Plan::Event` is a sealed set naming one node —
`NodeClosed`, `NodeReopened`, `PullRequestOpened`, `PullRequestMerged`,
`EdgeChanged`, `SubIssueChanged`, `HoldSet`, `HoldLifted`, `Assigned`,
`Unassigned`, `BodyEdited` off the store's marks; `RunQueued`,
`RunStarted`, `RunFinished(conclusion)` off the executor, each with the
`dispatch_id` — or the synthetic `Reconcile(owner_repo)`.
`affected_plans(event)` resolves what the event reaches through
`GraphReader#reached_roots`: the root of the node's parent chain and
the root of every plan with a node blocked by the node or by a plan
above it, read through `Store#blocking` (GitHub's `blocking`
connection; a local store's inverse of its files' `blocked_by`); a
`Reconcile` is every active plan of the repo for the driver identity —
open, assigned to it, not held. Each affected plan is passed over under
its tick lock, the states said and the dispatches made confined to the
node, its chain and, transitively while readiness changes, what they
block; the `Handled` answers each plan's pass, the `states` and the
`dispatched`. Nothing of the event is believed beyond the ref and
nothing is kept between calls: the same event handled twice derives
the node running the second time and dispatches once, a held plan's
event dispatches nothing, a node another identity drives is said and
never started, and a run that finished after its driver exited is
found done by the next tick. Parsing GitHub's payloads into events,
the verb that hands them in and the relays are plans#121's later
nodes.

**A laptop driver and the pool.** One model, two relays — what differs
is who, where and whose
([plans#139](https://github.com/d3mlabs/plans/issues/139#tldr); the
whole relay table, the App's receiver and the Actions tick job beside
these, is plans#121's and lands in `docs/plan.md` with it):

| | A laptop driver (`build --local`, `build --watch`, `open`) | The pool (the stub's job, dispatched by a relay whose `plan.driver` is the build user) |
|---|---|---|
| Drives as | the operator's `gh` login — `plan.driver` unset; a plan assigned to you is yours | `d3mlabs-buildhost`, from the deployment's system file; a plan assigned to the build user is the org's relays' |
| Writes as | the operator's `gh` token — the claim, the marks, the PR and its commits are yours | the App installation token the body mints for the run — PRs authored by `ai-flow[bot]`, every mark the App's; the build user drives and never writes |
| A pass runs | on the laptop, as a `build-node` child in a worktree of the repo's checkout under `--local`; on a runner, as a `workflow_dispatch` of `dev-plan.yml`, under `--watch` | on a runner, as a `workflow_dispatch` of `dev-plan.yml`, the job admitted to the pool `plan.runner` names |
| Whose budget | the operator's login — every read of the tick, shared with everything else the operator does with `gh`; the driver paces itself to the hour's remainder | the App installation's — the tick's reads and the pass's writes; a node job's own reads, its repository's `GITHUB_TOKEN` |

Both derive the same facts from the same store, both list a node's runs
by name before they dispatch, and neither starts a leaf the other
drives: a plan is the one relay's whose identity is assigned to it, and
a board opened over the other's observes.

## dev agent run

```
dev agent run <prompt-file> --cwd <dir> [--model <id>] [--force] [--json] [--resume <session>]
```

Runs one prompt to completion through the configured agent provider
([Configuration](configuration.md#agent-providers)): the provider's
command is spawned as an [ACP](https://agentclientprotocol.com) server
over stdio in `--cwd`, the protocol's `initialize` reads what the agent
can do, `authenticate` runs when the agent advertises a method (the API
key is the provider's `auth.env` variable, read from the environment
alone), a session opens, the model is set, and the prompt is one turn.
The exit status is the run's verdict: a turn that ends on `end_turn`
without the CLI's own error line is success, and the agent's final text
is all that stdout carries — progress goes to stderr, so a shell may
capture the answer. `dev plan build-node` drives the same code
in-process.

| Flag | Meaning |
|---|---|
| `--cwd <dir>` | The checkout the agent works in (required). Its `dev.yml` `agent:` block is the project's policy, below. |
| `--model <id>` | The model for this run. Resolution, highest first: `DEV_AGENT_MODEL`, `--model`, the caller's model (a build node's `model:`), the checkout's `agent: models: <verb>`, the deployment's `agent.models.default`, the provider's `default_model`; absent everywhere, the agent's own default. An id the agent's catalogue lacks fails loudly, listing what it offers. A laptop whose provider differs from the deployment's passes the deployment's default over with a notice and rides its own provider's. The resolved id and its source are on the summary line and on the `--json` stream's first event; the model the run actually ran as — the one selected, else the one the agent opened the session with (ACP's `models.currentModelId`) — is on the end line, the `--json` stream's `end` event, a build node's result line and its PR stamp. |
| `--force` | Allow every permission request. Without it only read-only tool kinds (`read`, `search`, `fetch`, `think`) are allowed and anything that would change the checkout is rejected — an inspection pass. |
| `--json` | Stream NDJSON on stdout: every `session/update` as the agent sent it, with dev's own events interleaved — `start` (provider, model, source), `decision` (a permission answered), `resume` (a transport error resumed), `notice`, `end`. Every line carries `"schema": "dev.agent.stream/1"`. |
| `--resume <session>` | Load that session instead of opening a fresh one. An agent without `session/load` gets a fresh session and a prompt telling it what it continues, with a notice. |

A turn the agent CLI ends on its own transport error (a text ending in
`Error: RetriableError: …`) is resumed in the same session after a
20-second backoff, for as long as it keeps ending that way; the final
text keeps every turn as a paragraph. A `session/prompt` the agent
answers with a JSON-RPC internal error (`-32603`) instead of a stop
reason is resumed the same way, at most three times in a row — a turn
that completes resets the count — and the stream shows it as
`Error: InternalError: …`. A stop reason other than `end_turn`, a turn
ending on another CLI error, or any other JSON-RPC error fails the run,
naming it.

The checkout's `dev.yml` may carry an `agent:` block
([dev.yml](dev-yml.md)):

```yaml
agent:
  models:
    run: <model id>          # per dev verb: run, build-node
  mcp:
    allow:
      - name: github         # passed to the agent as ACP mcpServers on session/new
        command: gh-mcp
        args: [serve]
        env: [GH_TOKEN]      # variable names; values come from the environment
```

Nothing else configures the agent: dev runs no vendor subcommand and
reads no vendor config file. A provider whose command is not on PATH
refuses with the catalogue's `install:` line; the CLI is installed by the
agent role's host converge, never by `dev up`
([Runners](runners.md#confined-identities)).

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
