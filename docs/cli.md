# CLI conventions

How dev finds a command, what its verbs mean, how it parses flags, and how
it reports errors.

## Finding the project

dev walks up from the current directory to the enclosing git repo root and
reads the `dev.yml` there. Builtins marked *anywhere* below run without one.

### Inside dev's own checkout, dev is the checkout

When the project found is dev itself — its `dev.yml` says `name: dev` and
`bin/dev` and `lib/dev.rb` sit beside it — the installed dev runs the
checkout's `bin/dev` in its place, with the same arguments and working
directory, under the checkout's shadowenv. `dev test` runs the checkout's
tests with the checkout's code, `dev --version` prints the checkout's
`VERSION`, `dev release` cuts a release with the verb as the checkout
defines it. The decision is the launcher's, in the sh half of `bin/dev`,
before any Ruby of the installed dev reads the `dev.yml` — so a `dev.yml`
key the checkout's code is the first to define never has to pass the
installed dev's reader.

The handoff waits for the checkout's lock: the project shadowenv exists
and `bundle check` passes under it. Until then the installed dev runs the
verb itself, which is how `dev up` installs that lock in a fresh clone or
a CI job; the next `dev` runs the checkout. A `dev.yml` the installed dev
cannot fully read does not stop that `dev up`: see [dev.yml is read by
older devs](dev-yml.md#devyml-is-read-by-older-devs).

## The command tree

`dev` is the root of a tree. Any command may have subcommands: `dev deps
update`, `dev runner status`, a project's `dev test unit`. Resolution reads
argv one word at a time: a word naming a child descends; the first word that
does not is where the command's arguments begin.

A command with nothing of its own to run prints its usage when invoked bare,
so `dev` lists everything, `dev deps` lists its verbs, and `dev help <path>`
prints the same view for any node. Listings mark commands with children by
a trailing `…`.

A project may declare a command on a builtin's name. `run:` on a builtin
(`up:` is the usual case) runs after the builtin's own body. Both receive
the same words: the builtin reads its own flags out of them (`dev up
--target X` narrows the install with or without an `up:`), and the script
receives every word as typed — a flag the builtin does not declare,
`--help` included, is the script's, not a usage error. Subcommands merge
child by child: new children are added, same-named children replace the
builtin's.

## Command vocabulary

Builtins are nouns with verbs — `dev deps update`, `dev runner status`,
`dev plan push` — plus bare verbs at the root for the project lifecycle:
`up`, `down`, `build`, `run`, `package`, `deploy`, `release`. The shape is `gh`'s,
and so are the expectations it sets. Every builtin follows the rules below;
one that does not is a bug.

**A bare noun lists its verbs and does nothing.** `dev deps` and `dev runner`
print the verb list, the same view as `dev help deps`. Nothing a noun does
happens without a verb.

**A verb means the same thing under every noun.**

| Verb | Meaning |
|---|---|
| `status` | Reads and reports. Changes nothing. |
| `check` | A verdict for CI and scripts: exit 0 when the state is as declared, non-zero otherwise, with what disagrees printed. |
| `install`, `up` | Bring the machine to a state the project already recorded — the lock, the manifest. They read that record and resolve nothing. |
| `update` | Moves the record: re-resolves and writes it. |
| `register` / `unregister` | Enroll this host with, or retire it from, a remote. |
| `pull` / `push` | Copy the remote's version here, or this copy to the remote. |
| `link` | Attach a local file to a remote thing, creating the remote thing when none is named. |
| `new` / `init` | Create a remote thing, or scaffold local files. |
| `path`, `get`, `list` | Print a value and nothing else. |
| `exec` | Hand this process to a command run where the noun says (`dev container exec -- <command>`): the command's stdio and exit status become the caller's; dev is gone. |
| `hold` / `resume` | Set or lift the flag that keeps a remote thing from being acted on (`dev plan hold <ref>`): a readback of the flag is the verdict. `resume` lifts every such flag the thing carries — `held`, and the `failed` a pass left — resets the rework count on the thing's open PR, and says which. |
| `open` | Shows a remote thing in the terminal, to inspect it and act on it by key (`dev plan open <ref>`): nothing changes until a key says so — opening claims nothing, and what another identity drives is observed, not driven. Needs a terminal, and off one refuses naming the verb that prints the same thing (`dev plan graph <ref>`). |
| `rework` | Asks another pass over what a thing already produced (`dev plan rework <node>`): the `rework` label put on the thing and read back as the verdict, acted on at the next pass of whichever driver derives it, which lifts the label as it dispatches. |

A noun does not carry two verbs that answer the same question. `dev deps
check` is the verdict on the dependency state; there is no `dev deps status`
beside it.

**Queries are safe blind.** `status`, `check`, `path`, `get`, `list`,
`version` and `help` never prompt, never take `--yes`, and leave the machine
as they found it. A script, a hook or a job runs them without reading their
help first.

**A mutation with no target does one of two things**, depending on what it
touches.

- A local diff reviewed before it lands (a lockfile, a formatted file, a set
  of links): bare means all. `dev deps update` re-resolves every
  declaration; `dev skills sync` re-materializes every channel. There is no
  `--all` flag; naming targets narrows the verb (`dev deps update cmake`).
- Something irreversible, or state shared with others (an enrollment on
  GitHub, an issue body, a release): bare acts only when exactly one target
  is possible. Otherwise it lists the candidates and asks, or refuses and
  names what to pass. `--yes` skips a confirmation and never picks a target:
  `dev runner unregister --yes` with nothing named is refused.

**A mutation says what it changed.** Its last line names the outcome:
`dev: lockfiles updated — now run dev up to install.` (or `dev: deps.lock
is current.` when nothing changed), `pushed <file> to <issue>`. What it
lists is what changed, not what it left alone — a lock's kept pins are
not enumerated. A stale state found on the way to something else is a message
naming the verb that fixes it — `deps.lock no longer answers
dependencies.rb (not locked: ninja) — run dev deps update` — never that
verb run on the user's behalf.

**Help names everything.** `dev help <path>` for a leaf lists each of its
positionals and flags. The one-line description is one sentence with no
synopsis in it; the root listing's second column is that sentence.

## Flags

Every builtin and group declares its flags and follows the `gh` convention:

- `-h` or `--help` anywhere in a builtin's arguments prints that node's
  usage and does nothing else. `dev container up --help` is `dev help
  container up`.
- A `-`-prefixed word the node does not declare is a usage error: the
  message, the node's usage on stderr, exit 2.
- `--` ends flag parsing; everything after it is positional.
- A value flag takes the next word (`--labels x`) or an inline value
  (`--keep=3`). A value flag with nothing after it, or a switch given a
  value, is a usage error.

**Project commands have no flag vocabulary.** Their argv is forwarded
verbatim, `--help` and `--` included; the script owns its flags. A project
`run:` on a builtin's name owns that slot's argv the same way.

## Positional arguments

Every builtin declares its positionals, and its usage spells them: the
usage line names each in order — `<name>` for a required one, `[<name>]`
for an optional one, `<name>…` for one that repeats — and an `Arguments:`
block under the description explains each, in the `Flags:` style.

    Usage: dev deps update [<declaration>…]

    Resolve dependency constraints and write lockfiles: every pin moves, or only the named declarations and what they need

    Arguments:
      <declaration>  a dependencies.rb declaration to move to the newest version it admits

A builtin whose grammar is a choice of forms, such as `dev deps path`,
declares a synopsis instead; the usage line prints the synopsis, and the
`Arguments:` block still explains each placeholder it uses.

A builtin's description is one sentence, with no placeholders in it: a
listing's second column is that sentence, and the usage line is where the
grammar lives.

**Project commands have no positional vocabulary.** Their usage line
prints `[args...]`, since the script owns its arguments.

## Scope

Each builtin runs in one of three scopes:

- **anywhere** — no `dev.yml` needed: `cd`, `clone`, `config`, `cred`,
  `plan`, `learnings`, `skills`, `runner`, `engine`, `version`, `help`, and
  `up` (host layer only).
- **project** — needs a `dev.yml`: `deps`, `coverage`, `ci lint`,
  `cache status`, `cache gc`.
- **gated** — exists only when the project declares what it acts on:
  `build`, `run` and `package` need `targets:`; `deploy` needs a channel; `release`
  needs `commands: release:`; `down` and `container` need an `image` pin
  in the lock.

## Builtins

| Command | Purpose |
|---|---|
| `dev up [--no-cache]` | Converge host tooling, install the lock, bring the build container up, run the project's `up:`. `--no-cache` provisions from an empty data root to prove the cold path works. |
| `dev down` | Stop this checkout's containers; stop the engine if nothing else uses it. |
| `dev deps update [<declaration>…]` | Resolve `dependencies.rb` and write `deps.lock`: every pin moves to the newest its declaration admits; with names, only those and what they need. |
| `dev deps install [--group <name>] [--except <name>] [--integration <name>] [--target <name>] [--pinned-taps]` | Install the lock on this machine; `--target` narrows it to what the named targets' dependency closures demand. |
| `dev deps check` | Exit non-zero when the manifest, lock, or installed state disagree. |
| `dev deps path <target> \| <integration> <target>` | Print a locked target's path; a partial name when it leaves one target, qualified by its integration only when two pins publish the name. |
| `dev build [<target>] [--runner <label> \| --container]` | Make one target's stage: install what its dependency closure demands, build what it `depends_on:` first (each where its own placement says), then its builder; the name may be partial or omitted when it leaves one target. |
| `dev run [<target>] [--no-build] [--runner <label> \| --container] [-- <arg>…]` | Build (as `dev build` does), then run the target's stage through its `run:`, where the target is placed; the words after `--` go to the command; exits with its status. `--no-build` runs the stage as it is. |
| `dev test [-- <arg>…]`, `dev style [-- <arg>…]` | When dev.yml names a `target:` under the check: `dev run <target>` under the check's name, with `run`'s flags. |
| `dev coverage [--base <ref>]` | Judge the lines the working tree adds or changes against `main` by the coverage report `dev test` wrote: each line no test ran prints as `path:line`, exit 1 when there is one; the last line is the report's total. See [Coverage](coverage.md). |
| `dev ci lint` | Hold the workflows' `runs-on` against the pools of this repo's fleet: every job asking for `self-hosted` — and every role of a reusable workflow a job `uses:` from another repo at its ref — against the pools of `<owner>/fleet`'s latest deploy whose jobs may come from this repo. One line per demand; a label no pool reaching the repo serves exits 1 naming the fleet and the pool to ask for. A repo whose owner has no `fleet` repo, or one never deployed, gets one notice and exit 0. See [The fleet](runners.md#an-adopters-runs-on-dev-ci-lint). |
| `dev package [<target>] [--no-build] [--runner <label> \| --container] [--fetch]` | Build, then archive and stamp the artifact. `--fetch` brings a remote host's artifact into this machine's store. |
| `dev deploy <channel> [--release <version>] [--allow-stale] [--dry-run] [--runner <label>]` | Ship the channel: one archive per target its `targets:` declares. |
| `dev deploy --release <version> [--dry-run]` | Ship a release to every channel. |
| `dev deploy status [--release <version>]` | What each channel carries. |
| `dev release [<version>\|major\|minor\|patch] [--yes]` | Tag, push, release each target at the tag from the host that packages it, publish the GitHub release. |
| `dev release <version> <target> [--runner L \| --container]` | One target of an unfinished release: package it where it is placed and put it on the GitHub release from there. Never creates or publishes the release; `dev release <version>` run again finishes it. |
| `dev cd <query>` | Jump to a checkout by fuzzy name. |
| `dev clone <repo> [--path]` | Clone into the canonical path and land there. |
| `dev config list\|get <key>\|set <key> <value>` | Settings. |
| `dev cred get <namespace> <key>` | Resolve a credential and print it. |
| `dev cred set <namespace> <key>` | Store a credential; the value is read from stdin, or asked hidden at a terminal. |
| `dev engine up\|down [--force]\|status` | The per-user container engine. |
| `dev container up\|down\|reset\|status` | This checkout's images and containers. |
| `dev container exec [--preserve-env=<name>,…] [--image <name>] -- <command> [<arg>…]` | Replace this process with the command inside the checkout's running persistent container, the named variables passed valueless (`-e NAME`); refused when no image persists one, this host is the image, or the container is not up. |
| `dev runner up\|register\|status\|unregister [<scope>\|<dir>] [--yes]` | Runner host convergence and self-hosted runner enrollment. |
| `dev plan new <title> [--org \| --repo <owner/repo>]\|link <ref> [<file>] \| <file> [--org \| --repo <owner/repo>]\|pull <ref> [--org]\|push [<file>\|<ref>] [--org] [--force]\|status\|init` | Plans as GitHub issues. A ref is `n`, `#n`, `repo#n`, `owner/repo#n` or an issue URL; `--org` makes a bare `n` the org plans repo's. `new` and `link <file>` create in this repo, the org plans repo, or the one `--repo` names — unheld: a plan nobody is assigned to has no driver and is not driven, so nothing needs parking; assign it to start it (`gh issue edit <n> --add-assignee d3mlabs-buildhost`, or `build <ref>` from a laptop, which claims it). The pulled plan file under `.cursor/plans/` (`gh-<n>-<slug>.plan.md`) is the one local shape of a plan: `pull` writes the issue's body under an `<!-- ai-flow -->` header whose `store:` block carries the facts a `Node` is made of — state, labels, parent, `blocked_by`, sub-issues, PR, `read_at` — so a directory of pulled files reads as a `Plan::Store` (`Dev::Plan::LocalStore`); `push` sends the body alone, never the header, and reports the nodes an edit to a linked section reaches, refusing under a dispatched or running one unless `--force`. |
| `dev plan graph <ref> [--reach] [--deep] [--check] [--json]` / `graph --org [--deep] [--check] [--json]` | The plan printed — the verb for a script, an agent or a pipe, where `open` draws: the plan's DAG read off GitHub, the ref's subtree in topological order with derived states, a blocker outside it waiting in place, each row's driver in the column beside its state (`<login>`: the driving identity among the node's assignees — `d3mlabs-buildhost` when assigned, else the first listed — inherited from the nearest ancestor when it has none; `—` when no ancestor names one, and the plan is not driven); `graph` itself drives as nobody and applies no driver rule — a ready leaf reads `ready` whoever drives it, the column saying who; `--reach` adds what the subtree waits on, across plans; `--check` exits non-zero on a validity failure — a `## Subtasks` section still marked `<!-- dev-plan:subtasks staged -->` (apply it with `split --apply`, or delete the section), a `Target repos:` entry naming a repo the plan does not live in with no child there (*split it first*), a cycle, a Consumes entry no Provides answers, among the rules under *The graph* in `docs/agents.md`; `--json` prints the snapshot alone, each node carrying `driver` (the login, null for none) and `requester` (the logins a pass of it would be for — its human assignees less its driver, else its plan's up the ancestors, else its driver; null for a node nobody drives and no human is assigned to; a driver's pass puts the ticking event's sender before the driver). |
| `dev plan open <ref> [--reach] [--local]` | The plan on the terminal: a driver of the ref started paused and the board over it — the plan's root the top row, every node's row under it with its state, the check findings as `✗` and `i` sublines (a failure is a row, not a refusal; `b` is refused while one stands), the title `running · <dispatch id>` — the driver's status and id, no ref — counting the findings, the footer `paused — nothing dispatched until b`, the keys of `watch`'s board (`h`, `r`, `a`, `u`, `x`, `p`, `b`, `f`) — and nothing dispatched until `b`. Opening is looking: `open` claims nothing and writes nothing to the ref. On a plan nobody drives the footer reads `no driver — b claims and drives`, and `b` assigns the driving identity (`plan.driver`, else the `gh` login) to the ref, lifts its marks and starts the pass, as `build <ref>` does. On a plan another identity drives the board opens in **observe mode**: every node derived and drawn under that plan's facts, every row dimmed with the owner's login in its driver column, the runs the other relay dispatched listed by name, nothing dispatched here, the footer `observing — driver alice, nothing dispatched here`; `b` is refused naming the owner (``plans#1 is driven by `alice` ``), while `h`, `r`, `a` and `u` still write to the issues. The ref's hold and `failed` mark are not lifted: a held plan opens held, its root row reading `⏸️ held` and its nodes `held by its plan`; `r` on a node lifts the node's own marks, `r` on the root row the plan's — the row reads what the readback derives as the key lifts, and the driver passes again within a second. `--reach` opens what `build --reach` would drive, each plan the blockers lead into a top row of its own. Before its first pass the driver pulls every node it reached into `.cursor/plans/` — one pulled plan file per node, the plan's own among them, as `pull` writes them — and rewrites each file's `store:` block after every pass, a body you edited kept with its sync point; so the plan you opened is in your editor too. The driver picks its executor as `build`'s does: `b` dispatches each node to its repo's plan workflow, or runs it on this machine under `--local`; without `--local`, no pool configured and a driver of the ref running on GitHub are `build`'s refusals, before anything starts. `q` with nothing in flight ends the driver as `stop` would, its tally printed; with a pass in flight `q` detaches, the driver listed by `watch`; a driver without `--local` ends at a lull with its tally, as `build --watch`'s does, where the local one idles. A ref whose driver already runs on this machine re-attaches to that board, as `watch <ref>` does. No `--watch`, `--dry`, `--json`, `--model` or `--jobs`: no flag of `open` prints or changes what `b` dispatches — that is `build`. Needs a terminal; off one, exit 1 with `dev plan open needs a terminal — dev plan graph <ref> prints the plan`. |
| `dev plan split <ref> [--apply] [--model <id>]` | Decompose a plan into templated nodes. Bare `split` stages: the plan is pulled, the agent proposes, and the proposal is written into the plan's `## Subtasks` under `<!-- dev-plan:subtasks staged -->` as one line per node — `- <slug>: <title> — repo <owner/repo>` with its facts after dashes (`manual`, `consumes <slugs and refs>`, `rewrites <ref> @ <updated_at>`), `- <slug>: <ref> — <title>` for a node as it stands — and pushed, each new node rendered as a draft plan file beside the pulled plan (`.cursor/plans/split-gh-<n>-<slug>.plan.md`) whose header names its `slug:` and `plan:`; the staged plan passes `graph --check` over `LocalStore` first, or nothing is staged. Edit a draft and run the bare verb again: the section is rewritten from the files, no proposal asked. `--apply` creates the staged nodes blockers first as sub-issues with their `blocked_by` edges, the `manual` label and the plan's champion on a human's node, links each draft to its issue, rewrites the section as `<!-- dev-plan:subtasks applied -->` — the map of slugs to issues — and puts the native list in topological order; before the first node is created it puts `held` on a plan whose root lacks it and says so, so the new nodes wait for a review — a plan already assigned to a driver would start them the moment they exist — until `build <ref>` or `resume` lifts it; the split is the one verb that holds for you, `new` and `link` create an unheld plan (`plan.split_hold` — `DEV_PLAN_SPLIT_HOLD`, the user file, the system file; `true` unset, `false` leaves the plan as it stands). A re-run reconciles by slug: a retitled node is the same node, a new slug a new node. The model of the proposal is `--model`, else the checkout's `agent: models: split`. |
| `dev plan build <ref> [--reach] [--dry] [--local [--jobs N]] [--watch] [--model <id>] [--json]` | Drive a plan: every leaf of the ref's subtree, at any depth, run as its blockers finish — one driver drives the whole tree, and a sub-plan is derived from its nodes and never started. Driving is claiming: the driver drives as one identity (`plan.driver`, else the token's login; refused under an App or `[bot]` token naming the setting), and before anything is lifted it reads the ref's driver off its assignees — on a plan nobody drives it assigns the identity to the ref and says so (``claimed plans#1 for `jp` — its driver until released``), a plan another identity drives is refused naming them (``plans#1 is driven by `alice` ``, exit 1, after the ref's state event on the stream, its `driver` naming them); then the hold and the `failed` mark on the ref are lifted. Each pass starts the leaves whose driver is the identity — their own driving assignee, else the nearest ancestor's — and reports a ready leaf another identity drives, or nobody does, as `ready` with its driver beside it (`alice`, or `—` for none), never starting it — the tally counts it under `driven by`. A blocker outside the subtree waits in place, and a leaf whose blocker has no PR — or a PR that conflicts or is red, which is no base to stack on — is refused naming it; `--reach` follows the blockers into other plans, each plan entered said as a notice (`enters demo#2 — runs demo#20`) and each blocker another identity drives waited on as an external blocker (``waits on demo#3 — demo#30 (driven by `alice`)``) — a blocker nobody drives is claimed for the identity the moment the build would start it, the leaf and not its plan; nothing is asked. `--dry` runs, claims and lifts nothing, saying what it would (``would claim plans#1 for `jp` ``; ``plans#1 is driven by `alice` — a build would refuse``); `--json` streams NDJSON (`dev-plan-build/1`) on stdout alone — `check`, `state` (`driver` the login of the identity that drives the node, null for none; a built node's `pull_request.standing` one of `patch`, `pending`, `conflicting`, `red`, `mergeable`; `marks` the labels the node carries among `held`, `failed` and `rework`, `rework_requested` whether the hand's `rework` label is among them; `rework` the driver's verdict on a built node's 💥/❌ PR — `outcome` `due`, `spent` or `taken`, `passes`, `cap`, `author` — null elsewhere, null too under the label, whose reason is `rework asked`), `dispatch`, `wait`, `pause`, `budget` (once per pass, after its states: what the pass's reads cost against GitHub's hour, `cost`, `remaining` and `resets_at`), `paced` (the next wait stretched to what the remainder affords: the `tick` in seconds and the `resets_at` it holds to), `rework` (a hand's `rework` label lifted undispatched, the node's PR a base, merged or gone since the ask) and `tally` (its counts gaining `driven_by`, the nodes this driver left to another identity or to nobody, beside `held`). Each leaf is dispatched to its repo's plan workflow under `plan.runner`, the run linked — found by name first: the executor lists the node's runs (named `plan build-node <plan> <node> <id>`) and answers one in flight as the node's run, starting nothing, so two relays of one identity converge on one pass; the dispatch carries the `driver` input beside `requester`; `--watch` stays until the tally, re-deriving the plan as each run moves and every `plan.watch_tick` seconds (this machine's setting — `DEV_PLAN_WATCH_TICK`, the user file, the system file; 30 unset) while something changes — up to eight ticks apart while nothing does — so a PR merged or an issue closed by hand shows within a tick; the driver paces itself to its hour: when the passes its tick would make before the reset, at this pass's measured cost, would spend more than the remainder less a fifth (kept for the operator's own reads), the wait stretches to the window to the reset spread over the passes the remainder affords — the larger of that and the idle stretch, never past the reset — said as a `paced` event, the board footer reading `paced 4 m`, and the pass itself unchanged: a paced driver reads and derives what an unpaced one does, later; at the reset the tick is the normal one again; a read GitHub refuses for its rate limit holds the driver until the reset, then the loop goes on; on a laptop the watching driver is a process of its own and the command a watcher over its record, as under `--local` below (Ctrl-C stops the driver; its runs are GitHub's and go on, the tally naming them under `continuing`). `--local` runs the nodes on this machine instead, every ready node at once unless the machine's `plan.jobs` setting or `--jobs N` caps it: the driver is a process of its own, the command a watcher over its record — on a terminal the board redrawn in place, a built node's PR a row of its own under it with its standing (⏳ checks running or mergeability unknown, 💥 conflicting — its head does not merge, whatever its checks — ❌ a check failed, ✋ mergeable and green; `o` opens the issue on a node's row, the PR on its; a 💥 or ❌ PR whose last commit is a pass of this driver's derives 🔁 `rework` on its node and is dispatched as `build-node --rework` like a ready node, up to the checkout's `plan: rework:` passes per PR (three unsaid), counted in one comment on the PR — past the cap the node stays `built` reading `rework cap spent — 3 of 3, PR still ❌ red`, a hand's commit at the head reads `taken by \`login\``; `x` on a 💥 or ❌ row, or on its node's, asks one more pass regardless — the `rework` label on the node, `dev plan rework <node>` from a terminal — the row reading 🔁 `rework asked` at once and the pass dispatched, the label lifted, by whichever driver next derives the node) (`q` with a pass in flight exits and leaves the driver building, with nothing in flight ends the driver as `stop` would, its tally printed; Ctrl-C stops the driver, its tally printed) — on a terminal the local driver is *attended*: at a lull (nothing in flight, nothing ready, a node still open — a PR awaiting merge, a failure, a hold) it stays driving, the footer reading `driving — nothing ready: 2 PRs to merge, 1 failed`, passing at the idle cadence until a pass finds a node ready or every node done, so the build ends on `q`, on `stop` or at the plan's end; off a terminal, under `--json` and under `--watch` without `--local` the driver is unattended and ends at the lull with its tally — off one the driver's log tailed byte for byte, exiting with the driver's status; every driver started on this machine records its stream, its own log and each pass's log and run record (`<n>.json`, `dev-plan-run/1`: the pass's status and outcome, read by every driver, board and `graph` on the machine — a failed pass reads ❌ after a restart) under `$XDG_STATE_HOME/dev/plan-builds/<dispatch id>/`; the plan itself it leaves in the checkout's `.cursor/plans/` — every driver on this machine (`--local`, `--watch`, `open`) pulls every node it reached before its first pass, one pulled plan file per node with its `store:` block, and rewrites each file's block after every pass, a body you edited kept with its sync point, so the directory reads as the plan as of the last pass through `LocalStore` (`--dry` writes none); as it starts, a driver removes the finished and abandoned records last written more than the cache TTL ago (seven days), every node, tick and repository lock no process holds (`$XDG_STATE_HOME/dev/plan-locks`; a pass of the plan itself holds the plan's tick lock under `plan-ticks` for its duration, so two drivers of one plan on one machine pass one at a time — the waiting one saying so and naming `dev plan watch`; a node's pass holds its checkout's repository lock under `plan-repos` for each write to the shared `.git`, so passes standing up together never race a ref — the waiting one saying so and naming the lock), and the plan files a driver left past the same TTL that nobody edited — a running record, an edited file and a file written without a driver are kept whatever their age. |
| `dev plan watch [<ref> \| <dispatch id>]` | This machine's builds — `build --local`'s and `build --watch`'s — newest first — running or abandoned with their passes counted as the run records stand (`failed 1 · running 2`), a running build whose driver is paused (its record's `paused` flag: every pass derives and reports, nothing is dispatched until it lifts) as `paused`, finished with its tally's counts, abandoned with its last event's time, each with its age since its last write and *next build removes it* on a finished or abandoned one past the cache TTL — or the board of one: the newest build of a ref, or a build by its dispatch id. The board's rows are derived over the plan files the driver pulled and the run records beside them (nothing is read from GitHub), each plan the build follows a foldable row at the top of its tree with its `N of M`, its nodes under it, each row's driver in the column beside its state (`<login>`, or `—` for none) and a row whose driver is not the record's identity dimmed; the title reads `running · <dispatch id>` — the driver's status and id, no ref — and counts the check findings, which are sublines under their rows (`✗` failure, `i` notice), a plan's on its root row; the footer reads `driving` while a pass is in flight, `driving — nothing ready: 2 PRs to merge, 1 failed` at a lull (the `built` nodes awaiting merge, then the `failed`, `held`, `manual`, `placeholder` and `blocked` counts, the zeros left out, a plan counted through its nodes), or `paused — nothing dispatched until b` — followed, once a pass has said them, by the last `budget` line (`budget 4,120 left · this pass 31 · resets 11:34`) and the `paced 4 m` word while the driver's next wait is stretched to its hour; a build whose attended driver was ended by `q` at a lull is listed as finished with its tally's counts. `h` holds the focused row's issue and `r` resumes a held or failed one — the label writes `hold` and `resume` make, on a node's row the node's marks, on the plan's root row the plan's hold — the row and its dependents reading what the readback derives as the key lifts, the footer the act's word (`held demo#10`, `resumed plans#1 — lifted held`) until the next key; `a` hands the focused row's issue to the build user — `d3mlabs-buildhost` added to its assignees, no hold lifted (`r` does that; each is an event a relay ticks on) — and `u` releases it — the driving identity among its own assignees removed, so a node inherits its parent's driver again and a root becomes nobody's — the footer ``handed plans#1 to `d3mlabs-buildhost` ``, ``plans#1 is already handed to `d3mlabs-buildhost` ``, ``released demo#10 from `jp` `` or `demo#10 has no driver of its own to release`, the rows reading what the readback derives (a row read off the stream, with no plan files to read assignees from, says `f` refreshes them); `p` pauses the driver and `b` lifts the pause (refused while a failure finding stands, and on a plan another identity drives, naming them — a plan nobody drives `b` claims for the driver's identity first); `x` on a built node whose PR is 💥 conflicting or ❌ red — its own row or its PR row — asks a rework of the PR (`BoardActs#rework`, the write `dev plan rework <node>` makes): the `rework` label put on the node and read back, the footer its word (`rework asked for demo#10 — the row follows at the driver's next pass`, `a rework of demo#10 is already asked`, or the refusal — no open PR, a PR that is a base), the row reading 🔁 `rework asked` from the readback, ⏳ from the run record once a driver dispatches `build-node --rework` and lifts the label, the PR's standing from GitHub after — offered whatever the driver's status, the label waiting on the node for whichever driver next passes; each act wakes the driver, whose next pass is within a second, and `f` wakes it alone, for a pass now; Enter opens a node's details — state, plan, PR, last run, the marks the node carries (`held`, `failed`, `rework`), findings — where `l` opens its log, `o` the issue, `O` the PR; `q` leaves it — the driver building while a pass is in flight, ended as `stop` would end it (its tally printed) when nothing is. Needs a terminal for the board. |
| `dev plan stop <ref> \| <dispatch id>` | Stop a detached build — the newest build of a ref, or a build by its dispatch id — as Ctrl-C at its watcher would: the driver ends its passes and writes its tally, printed here with the stopped nodes under `stopped` — a dispatched driver's runs are GitHub's and go on, named under `continuing`. A build whose driver is not running is refused, exit 1. |
| `dev plan build-node <plan> <node> [--model <id>] [--local] [--rework]` | One node's agent pass in a worktree of this checkout's repo (`.git/dev/worktrees/<n>`, `dev up` run there first), with two ends: a PR on `ai/<n>-…` from the changes the agent left, or the node closed as completed when it left none and ended its message on a `Complete: <reason>` line; the worktree removed either way. A pass that leaves neither fails — ❌ *the agent changed nothing and stated no completion*, the `failed` label, the worktree kept, the node open for `dev plan resume`. One comment on the node per pass, posted ⏳ and edited into ✅ Built with the PR, ✅ Closed as completed over a ➖ comment carrying the reason, or ❌ naming the kept worktree; a pass never closes a node as not planned. Under a job the pass reads its dispatch off the environment the stub's body exports: `DEV_PLAN_REQUESTER` — the **requester**, who the pass is for — and `DEV_PLAN_DISPATCH_DRIVER` — the **driver**, the identity that dispatched it (the stub's `driver` input, `plan.driver` on the relay); both required, an empty one refused naming `dev plan init` to refresh a stub from before the input. The requester is derived by the driver under one rule: the node's human assignees (its assignees less its driver and any machine login — the build user, a `[bot]`), else its plan's the same way up the ancestors, else the sender of the event that ticked the pass, else the driver. The start comment names both (`🗣️ Requested by`, `🪪 Driver`), the PR's body ends `Requested by @a, @b.`, the commit carries the trailers `Requested by @a, @b` and `Driver @login`, and a review is asked of the requester's humans alone — a machine user is never asked, the pass noting `no review asked … the requester … is a machine user`. `--local` runs it outside a dispatched job, as the operator's identity. `--rework` is the same pass on the node's existing PR branch, for a built node whose PR is 💥 conflicting or ❌ red: the worktree on the PR's head, the branch squashed to one commit from its fork point and rebased onto the PR's base — a rebase that stops on conflicts is briefed to the agent as the unmerged paths and continued after it; markers left fail the pass with the branch as it was — then `dev up`, the agent's pass, and a push to the same branch under the same PR, the built comment saying what the rebase came to and the PR's body restamped on the base's head. A PR that is 💥 alone — conflicting, no check failed — whose rebase applied cleanly is pushed without the agent's turn (`dev up` still run, no brief assembled, the comment reading `rebased onto main cleanly — no agent turn`, the stamp `model:none`, the job summary `a rebase alone`): the PR's CI judges the rebased tree. A ❌ PR gets the turn, its rebase clean or not. Under a job it runs as the App, which cannot push workflows: the workflow changes the branch carried are taken out of the rebased commit and ride the pass's 🧩 patch with the agent's own. Refused for a node with no open PR, and for a branch whose head commit is not dev's — a person took the PR, and it is theirs to finish. The driver runs it for a request `x` or `dev plan rework` wrote, dispatched to the pools (`rework: true` on the stub) or as a child under `--local`; a local driver also runs it on its own for a node that derives 🔁 `rework` under the checkout's `plan: rework:` rule, the passes counted on the PR. |
| `dev plan drive <ref> --record <dispatch id> [build's flags]` | Hidden: the local driver's own process, which `build --local`, `build --watch` and `open` start for you and `watch` re-attaches to — never run by hand. |
| `dev plan build-driver …` | **Deprecated, dropped next release** ([plans#139](https://github.com/d3mlabs/plans/issues/139#rollout)): the verb every local driver process ran as, and the one a sub-plan's own driver was started by. It drives nothing now — a sub-plan is derived from its nodes and never started, and the local driver's process is `dev plan drive` — so the spelling parses its old flags, says so on stderr and exits 0, for a watcher from before the rename. |
| `dev plan hold <ref>` / `dev plan resume <ref>` | Put the `held` label on an issue / take `held` and `failed` off it and reset the rework count on its open PR (the count comment edited to no passes), one readback each, the last line naming which (`resumed dev#10 — cleared failed and reset the rework count`; `dev#10 is neither held nor failed, and carries no rework count`): a held node never runs, a held plan holds every node under it, a node whose pass failed carries `failed` until it is resumed, a node whose rework cap is spent stays `built` until it is resumed or a hand asks a rework. The hold is the owner's pause and the split's review gate, apart from who drives: a held plan keeps its driver and resumes under the same one; a plan nobody is assigned to is not held, it is nobody's — `new` and `link` set no hold. |
| `dev plan rework <node>` | Ask a rework of the node — one `build-node --rework` pass on its 💥 conflicting or ❌ red PR at the next pass of whichever driver derives the node (this machine's, the pool's, a one-tick handler's), whatever that driver's own rule says of the PR (the count on it spent, or a hand's commit at its head); the pass counts on the PR's comment like a derived one. The ask is the `rework` label on the node, put there as `hold` puts `held` and read back — the node derives 🔁 `rework asked` from it — and the dispatching driver lifts it before the executor is called, so two drivers of the node dispatch one pass; the last line says what it came to — `rework asked for dev#10 — the row follows at the driver's next pass`, `a rework of dev#10 is already asked` — and the board's `x` is the same act with the same words. Refused, nothing written, exit 1: a node with no open PR, a PR that is a base (`has a PR whose standing is mergeable, not conflicting or red — nothing to rework`). No driver is looked for: the label waits on the node for one; a label on a PR that became a base or merged before the pass is lifted undispatched by the next driver's pass and said as a `rework` event. |
| `dev plan apply-workflows <pr> [--dry]` | Push the workflow patch a dispatched pass withheld (the `.github/workflows/**` changes the App's token cannot push, left in the pass's comment under the `workflows-patch` label) onto the PR's head with your credentials, and lift the label. `<pr>` is `owner/repo#n`, `repo#n`, `n` or the PR's URL. `--dry` prints the patch and the files it touches. Refuses a merged PR, a patch that does not apply or a push the remote refuses (the worktree kept and named), exit 1. |
| `dev learnings sync\|status\|invariants\|init` | Org learnings read path. |
| `dev skills status [--json]\|sync` | Agent skill links. |
| `dev cache status [--ttl <span>] [--sizes]` | What the data root holds, and what `gc` would do with each entry. |
| `dev cache gc [--ttl <span>] [--tool-caches]` | Reclaim what no lock roots, no job holds and nothing used within the TTL. |
| `dev version` | Print the version. `--ruby` prints the Ruby this dev runs on instead — `ruby 4.0.6 /opt/homebrew/Cellar/ruby@4.0.6/4.0.6/bin/ruby` — the probe the formula's `test do` runs against an installed tree. |
| `dev help [<command>…]` | Usage for any node. |

## Errors

| Situation | Message |
|---|---|
| No git repo above the current directory | `dev: no git repo (with dev.yml) found above <path>` |
| Git repo without `dev.yml`, command needs one | `dev: found git repo at <path> but no dev.yml there` |
| Unknown command | `dev: Command '<name>' not found`, with the full path for a subcommand (`'deps bogus'`) and a pointer to `dev --help` |
| Unknown flag | `dev: unknown flag '<flag>' for 'dev <path>'`, then usage, exit 2 |
| Value flag without a value | `flag '<flag>' needs a value`, exit 2 |
| Switch given a value | `flag '<flag>' takes no value`, exit 2 |

## Staleness check

Every command starts with two checks: whether `deps.lock` answers every
declaration in `dependencies.rb` and pins nothing it no longer declares,
and whether `deps.lock` is what this machine last installed. A mismatch is
a warning on a workstation and an error in CI, naming the verb that fixes
it: `dev deps update` for the lock, `dev up` for the install. A
`dependencies.rb` dev cannot read is reported the same way. A project
without a `dependencies.rb` declares nothing and is not checked against a
lock. `dev up` and `dev deps install` are asked the first question only: a
lock behind the manifest is told before they install it; the stale install
is what they fix. `dev deps check` runs the same checks on demand; `dev
deps update`, `dev deps path`, help, completion and the host-global verbs
are exempt.
