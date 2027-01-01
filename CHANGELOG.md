# Changelog

What each release of dev changes for the people and machines that run
it, newest first, in [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)'s
shape: *Added*, *Changed*, *Deprecated*, *Removed*, *Fixed*. The
`## [Unreleased]` section is where a node's release text lands as it
merges; `dev release` ships it under the version it cuts. Why a change
was made, and what was rejected, is [`docs/DECISIONS.md`](docs/DECISIONS.md)'s.

## [Unreleased]

The driver is the assignee
([plans#139](https://github.com/d3mlabs/plans/issues/139#tldr);
[Rollout](https://github.com/d3mlabs/plans/issues/139#rollout)).

### Added

- The `plan.driver` setting (`DEV_PLAN_DRIVER`, the user file, the
  system file): the GitHub login a plan driver on this machine drives
  as. Unset, the token's login; refused under an App installation token
  or a `[bot]` login, naming the setting. Listed by `dev config list`.
  A deployment that runs ticks sets it to `d3mlabs-buildhost`.
- Each node's driver: the driving identity among its assignees
  (`d3mlabs-buildhost` when assigned, else the first listed), inherited
  from the nearest ancestor; a root with none is not driven. `dev plan
  graph` names it on every row (`— driver <login>`, `— no driver`), and
  `graph --json` carries `driver` and `requester` per node.
- The 🪪 `driven-by` node state: a ready leaf another identity drives,
  or nobody does, which a driver reports with the login and never
  starts — counted in the build's tally beside `held` (`driven_by`),
  and the `state` event's `driver` field.
- Driving is claiming: `dev plan build <ref>` and the board's `b` assign
  the driving identity to a plan nobody drives (read back, said in one
  line) and refuse a plan another identity drives, naming the login;
  `build --reach` claims each blocker nobody drives as it starts it and
  waits on one another identity drives as an external blocker.
- Observe mode: `dev plan open <ref>` on a plan another identity drives
  draws every node and the owner's runs, dispatches nothing, and says
  `observing — driver <login>, nothing dispatched here`; `b` is refused
  naming the owner. On a plan nobody drives the footer reads `no driver
  — b claims and drives`; `open` itself claims nothing.
- The board's `a` hands the focused row's plan or node to
  `d3mlabs-buildhost` (assigned, read back, the hold untouched) and `u`
  releases its driving identity (a node inherits, a root becomes
  nobody's), each said on the footer and on the keys line.
- The plan workflow stub's `driver` input, required, read by
  `build-node` as `DEV_PLAN_DISPATCH_DRIVER` and written in the node's
  ⏳/✅ comment as `🪪 Driver` beside `Requested by`; a pass's commit
  carries a `Driver @<login>` trailer beside `Requested by`. Adopters
  re-run `dev plan init`; an old stub's empty `driver` is refused by the
  verb, naming the refresh.
- `Plan::Issues#assign(ref, login)` and `#unassign(ref, login)`, with
  `AssigneeUnchangedError` on a readback that does not show the write;
  the driver record's `identity` field.

### Changed

- One driver per tree: the driver of a root starts every leaf of its
  reach at any depth; a sub-plan is derived from its nodes and never
  dispatched; the board and `graph` read one stream per driver. The
  plan workflow stub requires `node` (adopters re-run `dev plan init`;
  an old stub's empty `node` warns one release).
- A dispatch is found by name: `dev plan build` lists a node's runs
  under its dispatch name before starting one, and a run in flight —
  another driver's or an earlier pass's — is the node's run. A local
  driver's pass holds the plan's tick lock under
  `$XDG_STATE_HOME/dev/plan-ticks`, a second driver of the plan on the
  machine waiting for the pass to end; the stub's header names
  `plan-tick-<plan>` as the group a tick job declares.
- `dev plan new` and `dev plan link` no longer put `held` on the plan
  they create — an unassigned plan is not driven, so a new plan needs no
  `resume` before `build <ref>`; `split --apply` still holds an unheld
  plan under `plan.split_hold`, and `held` stays the owner's pause.
- A node's PR is reviewed by and attributed to its requester — the
  node's human assignees, else its plan's, else the sender of the event
  that ticked the pass, else the driver — in place of the login that
  started the driver; `d3mlabs-buildhost` and any `[bot]` login are
  never requested as reviewers. The stub's `requester` input carries the
  comma-joined logins (no refresh needed), and a hosted `dev plan build`
  without `DEV_PLAN_REQUESTER` is no longer refused.
- A leaf whose pass succeeded reads ⌛ `unmarked`, with the unseen mark
  as its reason, until the store shows the PR or the closure.
- A rework asked from the board (`x`) or `dev plan rework <node>` is the
  `rework` label on the node
  ([plans#128](https://github.com/d3mlabs/plans/issues/128#key-decisions)),
  read by every driver of the plan — a pool's, a relay's or this
  machine's — into 🔁 `rework asked`, and lifted by the one that
  dispatches the pass, or undispatched once the PR is a base or merged.
  `dev plan rework` no longer needs a running local driver; the `state`
  event carries the node's `marks` (`held`, `failed`, `rework`) and
  reads `rework_requested` off them; the details screen's `rework:` fact
  is `marks:`. The request file in the driver's record
  (`rework/<node number>`) is gone — a leftover is read by nothing.

### Deprecated

- `dev plan build-driver` — the local driver's process is `dev plan
  drive`, which `build --local`, `build --watch` and `open` start for
  you; a sub-plan is derived, never started, so nothing replaces the
  sub-plan driver. The spelling drives nothing and is removed next
  release.
- `plan.driver_runner` / `DEV_PLAN_DRIVER_RUNNER` — unused; `dev config
  list` marks it and `dev plan build`/`open` say so once. Removed next
  release.
- The plan workflow stub's empty `node` input — required now; the body
  runs an old stub's empty `node` one release under a warning, then
  refuses it.

### Fixed

- A node's PR row stays on the board and its PR line in the log while
  the PR is open, whatever the node's state — through a `running` or
  `failed` rework pass and under an `unmarked` node — and goes once the
  PR merges. The row was gated on the node reading `built` or `rework`,
  so a rework pass took it away.
- Passes dispatched together on one checkout no longer fail on `cannot
  lock ref 'refs/remotes/origin/<branch>'`: each write a pass makes to
  the checkout's shared `.git` — the base fetch and `worktree add` that
  stand its worktree, a push's fetch, a rework's base fetch — runs under
  a repository lock (`$XDG_STATE_HOME/dev/plan-repos/<owner>--<repo>.lock`,
  beside the node and tick locks, swept with them), and a pass waiting
  for it says so on its log, naming the path.
