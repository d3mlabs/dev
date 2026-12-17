# Runners

`dev runner` converges a machine as a runner host, enrolls it as a GitHub
Actions self-hosted runner, grants repositories access to the pools those
runners form, and inspects all of it. This page also covers how each kind
of build host — workstation, box, hosted runner — gets warm.

## dev runner

```bash
dev runner up                             # converge the host: engine, runner user, WSL side, job identities (register's first step)
dev runner register                       # this repo's build host: repo scope, label = the repo name
dev runner register --labels ue-engine    # a build host with custom labels
dev runner register --role ue-farm        # a role this repo's dev.yml declares (no group): at the repo
dev runner register --role agent          # a role this dev.yml declares with a group: at the org, in it
dev runner register --role d3mlabs/ai-flow:agent --slots 3      # the same by address, from anywhere; three jobs at once
dev runner register --role d3mlabs/ai-flow:agent --repo d3mlabs/snappy  # a repo's own lane in that role
dev runner register --org --labels ue-engine --group ue-hosted # a human's pool at the org, in a human-made group
dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent  # let a repo use the role's pool, from anywhere
dev runner grant d3mlabs/homebrew-d3mlabs --group ue-hosted             # let a repo use a human-made group at its org
dev runner grant                          # from a checkout referencing one role: this repo, that pool
dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent --revoke
dev runner status                         # three facts: the host converged, slots enrolled and where, this repo granted its pools
dev runner status --check                 # the host's posture alone, no GitHub; exit 1 on drift, `dev runner up` the remedy (every job runs it)
dev runner unregister d3mlabs             # by scope (the last part of a family's title in status) …
dev runner unregister ~/actions-runner    # … or by directory (Tab completes both)
dev runner unregister                     # lists this host's enrollments by scope and asks which
```

Enrollment is a machine fact, not a repo one: nothing is recorded in
`dev.yml` or any inventory file. Labels live on GitHub; the scope and the
runner group live in the runner directory's own `.runner` record. `dev
runner status` reads both back.

### Roles

A registration declares the **role** its runners play. The labels, the
runner group, the user the jobs run as, the scope, the runner name and the
directory all derive from it. The build host is the one builtin role;
every other role is declared by a project's `dev.yml`, and has an
[address](#role-addresses) — `owner/repo:name` — it can be named by from
any directory, or referenced by from another project's `dev.yml`.

| Role | Labels | Group | Jobs run as | Jobs run | Scope |
|---|---|---|---|---|---|
| build host (bare `register`, or `--labels`) | the repo's name, or the `--labels` set | none, or `--group` | the enrolling user | the checkout | the repo; `--org --labels` makes a human's pool at the org |
| a dev.yml role (`--role <name>` in its checkout, `--role owner/repo:<name>` anywhere) | as declared | `group:` when declared, pinned to the project's `workflows:` | the [confined identity](#confined-identities), `ai-agent`, when `confined: true`, else the enrolling user | the checkout | the declaring project's org, in the group, when the role declares one; the repo otherwise |
| a referenced role (`--role <name>`, `from:` in dev.yml) | as the declaring project declares them at the series this repo's lock pins it at | none | `ai-agent` when the declaring project says `confined: true`, else the enrolling user | the checkout (whose lock installs the tool) | the repo |

A repo declares its roles in `dev.yml`:

```yaml
runner_roles:
  ue-farm:                   # this repo's own fleet: repo-scoped, custom labels
    labels: [ue, gpu]
  agent:                     # an org role: its own group, this repo's workflows, a confined work step
    labels: [ai-ask, ai-edit, ai-split, ai-build, ai-learn]
    group: ai-flow
    workflows: [.github/workflows/ai-commands.yml, .github/workflows/origin-firing.yml]
    confined: true
```

| Key | Meaning |
|---|---|
| `labels` | Required. The labels the role's runners advertise. |
| `group` | The runner group the role's slots join at the org: a name, or `{ name: <name>, visibility: selected \| all }` (`selected` by default). Goes with `workflows`. |
| `workflows` | Paths under this repo's `.github/workflows/`. The group is restricted to them at the project's series tag, `v<major>` of the `VERSION` file: a project at `2.3.0` pins `owner/repo/.github/workflows/x.yml@refs/tags/v2`. A grouped role in a checkout with no `VERSION` is refused. |
| `confined` | `true` when the role's work step runs as a separate non-admin identity rather than the enrolling user. The declaration says only that; the identity is `ai-agent` on every host, and register converges it ([Confined identities](#confined-identities)). `false` (the default) runs jobs as the enrolling user. `job_identity: ai-agent` is read as `confined: true` for one release, with a notice; any other user there is refused. |

`--role x` that nothing declares is refused naming the three ways to
state a role (declare it, reference it, address it), as is `--role x
--labels y` (the role's labels are its declaration). The scope is the
declaration's too ([Scope](#scope)): `--org` beside a role that declares
no group is refused, and beside a grouped role it is implied — accepted
with a notice this release, refused from the next.

#### Role addresses

Every declared role has an address: `owner/repo:name`, the declaring
project and the key under its `runner_roles:`. `--role` takes one from
any directory:

```sh
dev runner register --role d3mlabs/ai-flow:agent --slots 3
```

The declaration is read from that project's `dev.yml` at its **series
tag** — `v<major>` of the `VERSION` on its default branch — through `gh`,
and bound as the project's own role: its pins at the project's repo and
series, its group, its `confined:`. A grouped role registers the org
pool it declares, from wherever the command runs; a role without a group
registers at the address's repo. `--repo a/b` makes either a/b's own
lane: repo-scoped at `a/b`, in the role's shape without a group. A
project whose default branch keeps no `VERSION`, or whose series tag has
no `dev.yml` yet (the tag follows the series' first release), is refused
naming the `@ref` form.

`owner/repo:name@ref` reads the declaration at that ref instead — a
branch, a tag, a commit — for a declaration not yet released
(`d3mlabs/ai-flow:agent@main`). The pins still follow the `VERSION` at
that ref. A spelling that names a repo but is not an address
(`d3mlabs/ai-flow`, `ai-flow:agent`) is refused naming the grammar before
anything is read.

Each address costs one read of the project's `VERSION` and one of its
`dev.yml` per run, whatever asks: two roles of one project, or a
reference and a status read of the same address, share the fetch.

#### Referenced roles

A repo whose jobs run on another project's role — cellbound-3d's editor
lane runs ai-flow's `agent` role — declares the lane as its own, by
reference:

```yaml
runner_roles:
  agent:
    from: d3mlabs/ai-flow    # ai-flow's agent role, as this repo's lane
```

`from:` is the declaring project's `owner/repo`, and stands alone: a key
beside it (`labels`, `group`, `workflows`, `confined`) is refused
naming the key, since a reference borrows the role's shape as declared.
A reference is an alias for the [address](#role-addresses)
`<from>:<name>` — `d3mlabs/ai-flow:agent` here — read at the **series
this repo is on**: when the repo's lock pins the declaring project (a
`gh` pin from that repo), the pin's major names the series tag the
declaration is read at — `d3mlabs/ai-flow:agent@v1` for a lock at 1.x,
the tag this repo's workflows call — so the lane's labels and
`job_identity` are the contract its jobs actually run on, however far
the declaring project's `main` has moved. The pin's minor is drift
within the series, not a different contract. A lock pinning nothing from
the project reads at the project's own series tag, as a typed address
does; one pinning it at a version of no series (a tag that is not a
release, a commit) is refused naming the `@ref` form. A reference to a
project that references the role in its turn is refused naming the
address of the project that declares it: a reference names the project
that declares the role.

A reference is satisfied two ways: by a lane of the repo's own, or by
access to the declaring project's pool. `dev runner register --role
agent` from the referencing checkout enrolls the lane at the repo: the
referenced labels and `confined:` (the identity converged on this host
like a declared role's), no runner group, the slot named `<host>-agent`,
its jobs running the checkout. `dev runner grant` from the same checkout,
with nothing else, admits the repo to the pool the reference names
([dev runner grant](#dev-runner-grant)). `--org` with a referenced role
is refused, naming the two things it could have meant: the org pool is
declared and registered by its owner — `dev runner register --role
d3mlabs/ai-flow:agent`, from any directory — and this repo's access to
that pool is the grant. `dev runner status` from the referencing checkout
reports the lane under the referenced role, read the same way — the
record's `role_ref` names the tag read, so the slot is held against the
series its workflows call; `--check`
leaves referenced roles out, since it asks GitHub nothing. When the host
also holds the declaring project's org family (its slots share the role's
labels), that family is held against the declaring project's group
contract, read at the address the reference aliases, from the referencing
checkout as from any directory; its frame says whether this repo is
granted the pool, and the footer whether the repo reaches the role — by
its lane, by the pool, or neither, with the verb that would make it so
([dev runner status](#dev-runner-status)).

### What a slot runs

A slot's jobs run the checkout they are given, whatever the role. A
deployed tool among what that checkout needs — ai-flow's `dev`, say — is
a pin in the checkout's lock, and the job's own `dev up` installs it the
way it installs every other pin. A host records nothing about which
release of anything its jobs run: that is the adopter's lock's to say,
and the adopter's workflow (`uses: …@v<major>`) to carry. Who reads a
series head is [Lifecycle: the channel contract](lifecycle.md#the-channel-contract); `dev runner` knows no
head. Its verbs are enrollment acts — a slot's registration, its service,
its labels, its reach — and nothing more.

dev 0.9.x wrote a **job-started hook** into each slot of a declared role
whose project deployed through gh (`.env` keys
`ACTIONS_RUNNER_HOOK_JOB_STARTED` and `DEV_STREAM`, the script
`dev-job-started.sh`) that installed the project's head before every job.
That hook is retired. Re-running `dev runner register` on a slot carrying
it removes the script and the two keys and bounces the service once, so
the runner rereads `.env`; `dev runner status` names a leftover hook as a
finding until then. Nothing else in a slot's directory is dev's.

### Scope

Scope is the declaration's, never the directory's. A role that declares
a `group:` registers at its project's org, in that group — the group
carries the workflow pin that makes an org pool safe — whether named in
the declaring checkout (`--role agent`) or by address from anywhere
(`--role d3mlabs/ai-flow:agent`). A role without a group, and a
[referenced role](#referenced-roles), register at the repo: only that
repo's jobs land on the slots, through any of its workflows, in no runner
group (a repo has none). A **build host** — bare `register`, or
`--labels` — is the repo's too: use one when a repo needs its own
hardware or its own concurrency cap — a repo whose jobs hold the one
Unreal editor enrolls one build host and has concurrency 1 by
construction. `--repo a/b` makes any role `a/b`'s own lane, at the repo.

`--org` is a human's flag, for the one registration with no declaration
to derive from: `--org --labels <set>` makes a custom set a pool at the
checkout's org, in `--group <name>` (`Default` without it). Beside a
grouped role the flag says nothing — this release accepts it with a
notice that it is implied; the next refuses it. Beside a reference or an
ungrouped role it contradicts the declaration and is refused, naming what
was meant: the bare form for the repo's lane, the address for the org
pool, [grant](#dev-runner-grant) for access to it. Beside `--repo` it is
refused whatever the role: `--repo a/b` is `a/b`'s own lane, and `a/b`'s
access to a pool is `dev runner grant a/b --role <address>`.

A repo owned by a **user account** has no runner groups, so there is no
org to register at: a build host and an ungrouped role register at the
repo; `--org` is refused, and so is a grouped role declared there — the
declaration names an org that does not exist. Declare the role without
`group:` and `workflows:` for the repo's own slots, or move the repo
into an organization.

Scope fixes the first clause of a family's reach. A registration at the
org lets a group fix which repos and which workflows reach the slots; a
registration at a repo fixes the repos to that one and leaves the
workflows open, whatever the role.

Any role registered at a **public** repo is refused. A repo-scoped
runner takes jobs from any of the repo's workflows, and on a public repo
that includes an approved fork PR's — a workflow file the fork's author
wrote. Only an org runner group can pin which workflows reach a runner,
so a public repo's runners must be org-scoped, in a pinned group.

What a registration gets, by the repo's owner and visibility:

| | Private repo | Public repo |
|---|---|---|
| **Organization** | A grouped role at the org, in its group; a build host, an ungrouped role, a reference or a `--repo` lane at the repo; `--org --labels` a human's pool | A grouped role at the org, in its group. Repo scope refused |
| **User account** | A build host, an ungrouped role or a reference at the repo; a grouped role refused | Refused: no runner groups exist to pin with. Move the repo into an organization, or run its jobs on GitHub-hosted runners (ai-flow's hosted-runner mode, [ai-flow#142](https://github.com/d3mlabs/ai-flow/issues/142)) |

ai-flow adopters: its README's *Choosing your runner setup* says which
runners ai-flow needs in each case and what else the public case requires.

GitHub routes a job to any online runner visible to the repo whose labels
cover the job's `runs-on`. There is no repo-beats-org priority, so an org
host and a repo-scoped runner sharing a label pool their capacity.

### Labels

Workflows demand labels (`runs-on: [self-hosted, <label>]`); enrollments
supply them. Three vocabularies:

- **A repo's own label**: its name as GitHub spells it, lowercased
  (`d3mlabs/cellbound-3d` → `cellbound-3d`). Bare `dev runner register`
  uses it; `--repo a/b` moves it. With `--role`, `--repo a/b` enrolls
  `a/b`'s own lane in that role — the role's labels and identity stay
  the declaring project's, the scope is `a/b`, and no runner group: a
  repo has none. A repo that runs on another project's role
  declares the lane itself instead, as a [referenced role](#referenced-roles),
  and registers from its own checkout; `--repo a/b --role owner/repo:<name>`
  ([address](#role-addresses)) is for a repo that declares nothing.
- **Custom labels** through `--labels`, for special fleets (`ue-engine`).
- **A role's labels**: what its `dev.yml` declaration lists. ai-flow's
  `agent` role carries `ai-ask ai-edit ai-split ai-build ai-learn`, one
  per slash command; its `orchestrator` role carries `ai-orchestrator`
  alone — the host `/build --split`'s poll loop runs on, which polls for
  hours and belongs on an always-on box with many cheap slots, never on
  an agent slot.

A label converges nothing by itself. What `register` converges for a role
is what the role declares: its runner group and, when confined, the
[confined identity](#confined-identities).

### Slots and names

A runner runs one job at a time. `--slots N` enrolls N runners —
`<name>`, `<name>-2`, … — each with its own directory and service and the
same labels. Re-running without `--slots` keeps the size it finds; a
smaller number lists the surplus and asks before retiring it. `dev runner
status` reports a family as one header per scope (`d3mlabs — 3 slots`).

A slot is a job at a time, not a warm tree. An agent slot's persistent
workspace is one checkout per slot, and GitHub picks the slot a job lands
on, so a repo with N visible slots on a host has N checkouts, each holding
only the build state of the jobs that landed on it. A repo whose builds
depend on that state — a UE project's `Intermediate/`, action history and
PCH — keeps one visible slot per host and lets its jobs queue: `--slots 1`,
as cellbound-3d's slot on its Mac is. More slots suit repos whose
checkouts start cold in seconds, which is what the org `agent` family
serves. The data root's engine and toolchain trees and the Linuxbrew
prefix are shared by every slot regardless; that is the warmth `dev up`
keeps ([Build hosts, cold to warm](#build-hosts-cold-to-warm)). Design
notes: [plans#92](https://github.com/d3mlabs/plans/issues/92).

A **family** is the runners one host enrolls in one role at one scope. A
host plays each role at most once per scope; registering the same role
again amends the family it finds. One host may hold several families at
one org scope (the agent set beside the orchestrator pool), and
`register` sizes and retires only the family it was asked for.

Runner names are `<hostname>-<role>` for grouped and dev.yml roles
(`mac1-agent`, `mac1-agent-2`, `mac1-orchestrator`) and the bare hostname
for a build host; directories are `~/actions-runner-<role>[-n]`. A family
that is already enrolled keeps the names it has; `--name` and `--dir`
override slot 1's. Which role an enrollment plays is read from the runner
group GitHub has it in (an org slot) and its labels on GitHub — an
enrollment sharing a label with the role is the role's, so a label set
that drifted is amended in place and one with nothing in common is
another family's — or, for an enrollment GitHub has lost, from the
runner group its `.runner` record names. The record names the group
config.sh registered into; `register` moves a slot between groups
afterwards and the record keeps the old name, which is why GitHub's
group is read first. Never from its name or directory.

### Runner groups

A runner group says which repos may use an org host's slots. Labels say
what a host can do, slots how many jobs it runs at once, the group who may
send them.

- A dev.yml role with `group:` sits in that group. `register` creates it
  when the org lacks it — the declared visibility, restricted to the
  role's `workflows:` at the project's series tag — and re-converges it
  when the console drifted.
- `--group <name>` is for human-made pools of build hosts; the group must
  already exist.

Registering a grouped role — from its declaring checkout, or by address —
admits the declaring project to its group, and no other repo. Every
other repo's access is its own act, [`dev runner grant`](#dev-runner-grant),
run once per adopting repo from anywhere.

**A public repository may only use a group restricted to workflows**; a
fork's pull request could otherwise run arbitrary code on the host.
Admitting a public repo to an unpinned group is refused, by `register`
and `grant` alike.

A repo's build host carries the repo's own label, which no org runner
advertises, so its jobs never pool with the org's.

### dev runner grant

```bash
dev runner grant [<owner/repo>] [--role <address> | --group <name>] [--revoke]
```

Lets a repository use a runner group — the access an org pool gates on
— or, with `--revoke`, takes it out. Nothing on any host changes and no
slot is enrolled, so it runs from anywhere: an operator's laptop, no
checkout.

```bash
dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent   # a role's pool, from anywhere
dev runner grant d3mlabs/homebrew-d3mlabs --group ue-hosted              # a human-made group at the repo's org
dev runner grant                                                         # from an adopter's checkout
dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent --revoke
dev runner grant d3mlabs/homebrew-d3mlabs --group ue-hosted --revoke
```

| Flag | Meaning |
|---|---|
| `--role <address>` | The declared role whose group is granted: an [address](#role-addresses), `owner/repo:<name>[@ref]`, or a name this checkout's `dev.yml` declares or references. The group is the declaring project's. Default: the one role this checkout references (`from:`). |
| `--group <name>` | A runner group at the repo's own org, by name: a human-made pool (`register --org --labels … --group <name>`), which no `dev.yml` declares, so nothing else can address it. The group must already exist. Not with `--role`. |
| `--revoke` | Take the repository out of the group's selection instead. |

The group is addressed one of two ways. `--role` takes an
[address](#role-addresses), read from the declaring project's `dev.yml`
at its series tag (`@<ref>` reads another), or a name this checkout's
`dev.yml` declares or references; the group is the one the declaration
names, at the declaring project's org. A [reference](#referenced-roles)
names the pool its lane borrows from, so a checkout referencing exactly
one role needs no `--role`; the repo defaults to the checkout's. Bare
`dev runner grant` in an adopter's checkout is therefore that repo's
access to that pool. `--group` names a runner group directly, at the
repo's own org — the pool a human made in the org's settings and filled
with `register --org --labels … --group <name>`, which no declaration
addresses. One of the two is required outside a checkout; inside one,
the default stays the single `from:` reference, and a checkout
referencing none, or several, is refused naming them. `--role` and
`--group` together are refused: one group, two spellings.

A role's group must already exist at the declaring project's org: a
host makes it with `dev runner register --role <address>`, which also
admits the declaring project. Grant refuses a group the org does not
have yet, naming that command. A group whose pins or visibility drifted
from the declaration is said, with the same register as its remedy; the
access is still written, under the public-repo rule as the group stands.
A named group the org lacks is refused naming the org's settings, where
a human makes one. A group declared `visibility: all` is open to every
repo: there is nothing to grant, and `--revoke` is refused since a
selection cannot narrow it. A role without a group has no access to
grant, and a grouped role declared by a user account's project — or a
`--group` for a user account's repo — has no org to hold the group; all
are refused.

Both forms write through the same path and the same public-repo rule: a
public repository may only join a group pinned to workflows. A role's
group is pinned by its registration; a human-made group is pinned only
if the human pinned it in the org's settings, which usually it is not,
so a public repo granted a human-made group is typically refused, the
refusal naming where the pin is made.

Your `gh` login needs `admin:org` at the group's org. It is probed
first, before anything is read or written; refused, grant names the `gh
auth refresh` that widens it and offers to run it at a terminal. `dev
runner status` from the repo's checkout reads the access back.

### The enrolled runner

Bare `dev runner register` makes the repo's **enrolled runner**: repo
scope, the repo's name as label. The lifecycle verbs dispatch to it from a
machine that is not a build's environment when nothing else is named
(`--runner <label>`, then the `lifecycle.runner` setting, then the
enrolled runner, then the project's container). "Available" is read from
the Actions API each time: a runner at the repo's scope with that label,
online. Busy counts; offline does not. See
[Lifecycle](lifecycle.md#dispatch-resolution).

### dev runner up

`dev runner up` converges the machine as a runner host: root-owned state,
run by the operator, rare, idempotent and headless. It is the first step
of `dev runner register`, so a host `up` already converged has nothing
left for register to refuse; and it is the remedy `dev runner status
--check` names when a host fact goes red in a job's log — a job inspects
host state and rewrites none of it. In order:

1. **The engine**, when the checkout pins an `image`: the same step as
   `dev up`'s, sized from this repo's `engine:` hint
   ([Containers](containers.md#engine-resources)).
2. **The host rule** on Linux: the shared data root, the
   [runner user](#linux-the-runner-user), its gh login, and what that
   login can read of the checkout's lock.
3. **The WSL side**, inside a WSL2 distro: the [keepalive, systemd and
   `.wslconfig`](#wsl2).
4. **The confined identity**, `ai-agent`, when a role at hand declares
   `confined: true` — the checkout's roles (a referenced role's read at its
   address, at the series the lock pins its project at) and the roles each
   enrolled slot's registration record names, so `up` from any directory
   re-converges what `--check` holds the host against
   ([Confined identities](#confined-identities)).

What `up` must ask for — the runner user's gh token, a WSL restart — stops
it with the command to run instead. It touches no slot: no service is
bounced, and a job running on the host runs on. Nothing is recorded; `dev
runner status` reads the same facts back. `up` takes no flags: what it
converges is the checkout's and the enrollments' to say, and the runner
user is the rule's.

### What register does

1. **`dev runner up`**, as above, with the registered role's confinement
   among the ones at hand.
2. **The enrollment.** An existing enrollment at the scope has its labels
   amended in place on GitHub; re-running is the no-op and the drift
   repair. Only a scope nothing serves gets the full ceremony: download,
   registration token through your `gh` auth, `config.sh --unattended`,
   service install. A repo-scoped runner whose role now registers at
   the org deregisters at its old scope first.
3. **The confined identity's per-slot facts**, when the role is confined: the
   `_work` tree as a group space and the runner service environment
   ([Confined identities](#confined-identities)). The one service bounce register
   makes is this slot's own.
4. **The retired job-started hook**, per slot: removed when a slot still
   carries one from dev 0.9.x ([What a slot runs](#what-a-slot-runs)).
5. **The registration record**, per slot: `.dev-registration` beside the
   slot's `.runner`, written as the enrollments' owner — the checkout
   register ran from, the repo, the scope, `--role` as typed, whether
   `--repo` was given, the confined identity when the role has one
   (`confined_as: ai-agent`; read from `job_identity` in a record an
   earlier dev wrote), the dev that wrote it,
   and the role's [address](#role-addresses) with the ref it was read at
   (`role_address: d3mlabs/ai-flow:agent`, `role_ref: v2`; no ref for a
   declaration read from the checkout's tree, neither for a build host).
   It is what `dev runner status` reads to name the exact run that
   converges a slot and the checkout to run it from, wherever status
   itself runs.

Register never takes over another runner's registration. Runner names are
unique per scope; a name held by a registration that is not this family's
own is refused, naming the holder — pass `--name` to enroll beside it.

Two states make register stop and ask before enrolling fresh (`--yes`
answers; headless the answer is no, and the by-hand `dev runner
unregister <dir>` lines are printed): more than one local enrollment for
the scope, or GitHub listing the runner offline.

Flags: `--role`, `--org`, `--repo`, `--slots`, `--group`, `--yes`,
`--labels`, `--dir`, `--name`.
`--org --labels` and `--role <address>` need no checkout; bare register
and `--role <name>` do. `--org` and `--repo` never go together: a repo's
access to a pool is [`dev runner grant`](#dev-runner-grant).

### Linux: the runner user

On Linux the enrollment belongs to a dedicated user, `runner` by rule,
with no sudo, no password and no access to your home. The runner user
owns the enrollment directory, the service's identity, and the `gh` login
jobs fetch private dependencies with; you mint the registration token and
install the service unit. A job never runs with your credentials.

Nothing records the name. `dev runner up` hands brew's prefix to the
runner user, so a host whose prefix belongs to a user other than you is a
host already handed over, and its runner user is that user: up, register,
`dev runner status` and `up --help` read the name from the prefix's
owner, and every by-hand command they print spells it.

`dev runner up` converges in one sudo session: the shared
[data root](data-root.md#the-linux-root-is-shared), the runner user (in
groups `docker` and `dev`), Homebrew's shellenv in
`/etc/profile.d/linuxbrew.sh`, brew's prefix handed to the runner user
(jobs upgrade dev through brew, and brew has one owner), and the
deployment tap trusted by the runner user and by you (brew's trust is per
user, and your own `dev up` reads the tap's formulae as you).

Then up logs the runner user in to gh. At a terminal it asks for a
**machine user's** token — a dedicated account with read access to what the
jobs fetch, never an admin's — and hands it to `gh auth login
--with-token` on stdin; dev never stores it. Headless it prints the command
and stops: `sudo -iu runner gh auth login --with-token`.

With a checkout, up checks the runner user can reach every `gh` pin's
repo and every image's floor package, and stops while one is
unreachable, printing the grant to make — so register never enrolls a
host whose jobs would fetch red. `dev runner status` reports the same as
host facts.

After the handover, package work by hand on that host is `sudo -iu runner
brew …`. Your own `dev up` in a checkout there does two different things
with brew. The host half — dev's self-update and the org Brewfile — is
skipped: it is host state the jobs converge on their next run. In a
checkout the skip is silent; outside one, `dev up`'s summary says so
and names the owner (`dev: host layer converged — brew tooling is
runner's and was skipped (jobs converge it; by hand: sudo -iu runner dev
up)`), so a `dev up` run to upgrade dev never reads as success over a
self-update that did not run. To converge it by hand — to test a
release before the next job, or to repair the box — run `dev up` as the
prefix's owner, outside any checkout: `sudo -iu runner dev up`, the
command `dev runner status` prints on its host tooling line when the
host is behind. `dev up` is the upgrade — brew's update and the scoped
upgrade of dev itself, or its reinstall at the tap's version when the
tap was pointed back — so there is no `brew upgrade` to type. The
checkout's pins (`dependencies.rb`) are project state nobody converges
for you, so your own `dev up` installs them through the runner user's
brew, asking your password once (`sudo -u runner <prefix>/bin/brew …`);
no sudoers line is written for it — a sudoer gains nothing from one, and
dev builds no new grant. Without a terminal the same write runs `sudo -n`
and a refusal is reported, never prompted for. An enrollment owned by
anyone but the runner user is drift and is re-enrolled as the runner user
on the next `dev runner register`.

Macs have no runner user: the service is your LaunchAgent.

### Mac: the jobs' gh credential

On a Mac the enrollment is yours, and so is the gh login — but it lives
in the login keychain, which a process launchd spawns cannot read: a
job's `gh auth token` answers nothing, and the `d3mlabs/dev/up` action
stops at its toolchain check. The jobs' credential is therefore
`GH_TOKEN` in each slot's `.env`, the file the runner exports to every
job; gh reads the variable before any stored login. The token is a
machine user's, the same one the Linux rule hands to the runner user's
`gh auth login` — never yours.

Register ensures it for every slot it enrolls or amends: a slot whose
`.env` carries the key is settled; for one without, register asks for
the token once (hidden input), checks it through gh with the variable set
as a job would see it, appends the line, makes the file owner-only and
bounces the service, since the runner reads `.env` at start. Headless it
prints the two commands to run by hand and stops. `dev runner status`
names a slot without the key as drift (`jobs have no gh credential`),
with register as the remedy.

### WSL2

A WSL2 distro stops ~20 s after its last client session ends, and systemd
units inside are not sessions, so after a reboot nothing starts the
runner. Inside a WSL2 distro `dev runner up` also converges:

- a **logon keepalive** — a Task Scheduler task,
  `Start-WSL-<distro>-Runner`, that holds a client session
  (`conhost.exe --headless wsl.exe -d <distro> -u root -- sleep infinity`)
  with no time limit;
- **systemd** in `/etc/wsl.conf`;
- the **`.wslconfig` ratchet** for the checkout's `engine:` hint.

These need Windows interop, which only a shell opened on the Windows
desktop has; from a service or an ssh login up refuses and says where to
run. The files are written first, all of them; then up reads what is in
effect — systemd running, the VM's memory and processors — and when it
falls short of what was written, stops non-zero naming every shortfall
and the one restart, which is yours (dev lives in the VM it would stop):
`wsl --shutdown` from Windows, then `Start-ScheduledTask -TaskName
'Start-WSL-<distro>-Runner'` (or a log off and on) to bring the distro
back under the keepalive, then `dev runner up` again, which reads the
facts back. `dev runner status` reports all of this in the host frame.

### Confined identities

A role declaring `confined: true` runs its work step as a separate
non-admin identity rather than as the enrolling user — the shape for a
role that runs an AI agent in jobs (ai-flow's `agent` role). The
declaration says only that the role is confined; the identity is
**`ai-agent` on every host** — neither the declaration nor the host
names it, as neither names the runner user. One name is what makes a
confined role's record, its sudoers drop-in and `dev runner status`'s
reading of them the same thing everywhere. Register writes the name into
each slot's `.dev-registration` (`confined_as`) and service environment;
a record naming another user (a register that let the host name it) is
drift `dev runner status` reports on the slot's line, and the next
register rewrites. `dev runner up` converges, idempotently and with admin
prompts, when a role at hand is confined:

- a non-admin **confined identity user**, `ai-agent` (the *job
  identity*, in the host's terms), with its own home and no sudo;
- the **`dev` group** with both the runner identity and the job identity
  in it;
- one **sudoers edge**: runner user → job identity (`NOPASSWD:SETENV`),
  so the service spawns it. There is no edge back: the job identity
  writes no brew prefix — pins are converged dispatcher-side before it
  spawns, gems land in a home it owns — and a brew write as the prefix
  owner would be arbitrary code as that user (on Linux, a docker-group
  user). A drop-in still carrying the older identity → owner brew edge is
  rewritten without it, and `dev runner status` reports such an edge as
  drift;
- the shared **data root** (provisioned on a Mac and, when an existing
  root is not what `dev runner status` inspects — group `dev`, setgid,
  group-writable throughout — re-granted tree and all; asserted on
  Linux), brew's lock directory as a group space, and the deployment tap
  trusted by the job identity;
- on a Mac, the identity's own **colima** engine when the repo pins an
  image. A Linux host has no engine to give a user of its own; there,
  for a checkout that pins an image, [the container is the
  identity](#linux-the-container-is-the-identity);

and register, after enrollment and per slot, the `_work` tree as a group
space and the **runner service environment**: umask 002,
`AI_FLOW_AGENT_USER`, `AI_FLOW_AGENT_GROUP`, `AI_FLOW_RUNNER_SLOT` — the
names the dispatcher spawning the identity reads. An in-container slot
carries `AI_FLOW_AGENT_SPAWN=container` in place of the user.

What the identity needs beyond this — an agent CLI, say — is the declaring
project's to install; dev converges none of it.

#### Linux: the container is the identity

On a Linux host whose checkout pins an image, a confined role's identity
gets no OS user and no sudoers edge. The only engine on a Linux box is the
runner user's docker, whose socket is root-equivalent across the user
line, so a user of the identity's own could never build an image-built
repo there without a path to that socket. The project's persistent
container is the identity instead: the dispatcher execs the agent into
the checkout's container, where the image's user carries the runner
user's ids ([Inside the container](containers.md#inside-the-container))
and sees the three mounts
every build command sees — the data root, the checkout at its own path,
the Linuxbrew prefix volume — and nothing else of the host: no docker
socket, no sudo, no runner or operator home. The container's commands
are native there (`dev test` needs no engine inside).

`dev runner up` converges, for such an identity, the runner user's
membership of the `dev` group and the data root's cooperative shape — what
the container writes the tree and the store through — and register, after
enrollment, the same `_work` grant as every slot's, and the service
environment as
`AI_FLOW_AGENT_SPAWN=container`, `AI_FLOW_AGENT_GROUP`,
`AI_FLOW_RUNNER_SLOT`, with no `AI_FLOW_AGENT_USER`: the dispatcher reads
exactly one of the user and the spawn. No brew lock directory is shared
and no tap is trusted for the identity: it is not a brew user on the
host. The identity's name (`ai-agent`, as above) still frames the
register run, rides in the registration record and titles the identity's
facts in `dev runner status`; nothing on the host answers to it.

A box carries both shapes at once: host-side slots for its repos that
build on the host, with their `ai-agent` user and edge, and in-container
slots for the repos that pin an image. An in-container `up` leaves the
user and the edge alone (they are the other slots'), and a slot
re-registered from one shape to the other has its drop-in rewritten and
its service bounced.

`dev runner status` run from such a checkout reports the identity as the
runner user's membership, the data root, and the engine line —
`in-container: the agent runs in the checkout's persistent container as
the runner user's ids — no OS user, no sudoers edge, no engine of its own
(the container is the boundary)` — with no user, sudoers-edge or
brew-lock line, since the identity has none.

### dev runner status

The machine's view, framed by subject at a terminal and plain through a
pipe: one frame for the **host**, then one per **role family** — this
host's slots sharing a scope and a role, the title ending with the scope
(`agent · 3 slots · d3mlabs`, `agent · 1 slot · d3mlabs/cellbound-3d`,
`build-host · 1 slot · JPDuchesne/snappy`). The scope is the argument
`dev runner unregister` takes, and the title is the one place that says
it: a slot's directory is named from its history, not its scope. Every
line is a fact with a verdict (`✓`, `✗`, or `?` when GitHub could not be
asked), and the box and a Mac render the same shape.

The host frame carries what is true of the machine regardless of its
slots: the runner user and its gh login with the token's expiry, who owns
the toolchain, whether that identity can read this checkout's lock
(every `gh` pin's repo, every image's floor package), the confined
identity's facts — `ai-agent`'s, when a confined family is enrolled or a
confined role is at hand and the user exists (the user, group
memberships, the sudoers edge and the absence of a brew edge, data root,
brew locks, engine; an [in-container
identity](#linux-the-container-is-the-identity) has only the runner
user's membership, the data root and its engine fact) — the WSL
keepalive and systemd facts inside a distro, and host tooling against
the org Brewfile.

Status reads three facts, and each has one verb. The **host is
converged** — the host frame — and every red line there names `dev
runner up`. **Slots are enrolled** in a role at a scope — the family
frames — and a red slot or reach names `dev runner register`. **This
repo is granted** a pool — the `granted:` line of an org family's frame,
the lines after the frames for roles this checkout demands, and the
`reaches:` footer — and a repo that is not names `dev runner grant`.

Roles are held against their declarations, wherever status runs: the
directory it runs from does not decide what a slot is held against. A
slot's registration record names the [address](#role-addresses) it was
registered by and the series tag the declaration was read at, and the
declaration is read there again; a record from a checkout names the
checkout, and its `dev.yml` is read — its declarations bound to the
recorded repo (gh is not asked; the record spells it) at the checkout's
series, its [references](#referenced-roles) read at the addresses they
alias, at the series that checkout's lock pins each declaring project at.
In a checkout, the roles its own `dev.yml` declares and references are
held against too, on top, a reference read the same way and held as the
declaring project's own role — group contract and all — so an org family
is judged from a referencing checkout as it is from the declaring one. A
slot registered before dev kept the record, of a role no checkout at
hand declares, is known by its runner group alone: its frame is titled
by the group, its reach reads `?` with the clauses as GitHub has them,
and the line names the register by address that records it.

Every remedy names one of the three verbs, runnable from any directory.
A slot that keeps its record names the recorded run — `re-run dev
runner register --role agent from /Users/me/src/plans`, the command as
it was typed, less a flag the role implies, and where it ran (`from any
directory` for a slot registered by address or `--repo` outside one). A
slot without a record names the role's address — `re-run dev runner
register --role d3mlabs/ai-flow:agent`, with `--repo owner/repo` for a
lane at a repo other than the declaring one — or, for a build host, its
repo (`--repo`) or its labels at the org (`--org --labels`). When the
record was written by another dev, the red line adds `registered under
dev 0.9.35 (this is 0.9.37)`, which tells a posture change in a dev
release from a host that drifted on its own.

Each family frame opens with its **reach** — what GitHub lets this
family's slots run, compared with what the role expects — as one fact in
three clauses:

```text
orchestrator · 2 slots · d3mlabs
✓ reach: jobs from every d3mlabs repo
         via d3mlabs/ai-flow/ai-commands.yml@v1, d3mlabs/ai-flow/origin-firing.yml@v1 only
         runs-on ai-orchestrator
✓ box-orchestrator, -2 — online · service installed · runs as runner
```

A slot still carrying the job-started hook dev 0.9.x wrote ([What a slot
runs](#what-a-slot-runs)) breaks out as a red slot with the finding
`job-started hook left from dev 0.9.x (dev-job-started.sh)`; the next
`dev runner register` removes it. On a Mac, a slot whose `.env` carries no
`GH_TOKEN` ([the jobs' gh credential](#mac-the-jobs-gh-credential)) breaks
out the same way, with `jobs have no gh credential`; register writes it.

The mechanism behind the reach — the group's name, its visibility, its
workflow pins, a repo registration — is not a fact of its own: it is
printed only under a ✗, as the `cause:` line, with the remedy when a
clause drifted (`re-run dev runner register --role agent from
/Users/me/src/plans`, or, for a slot without a record, `re-run dev
runner register --role d3mlabs/ai-flow:agent`). A build host sitting in
the unpinned `Default` group and a grouped role whose group lost its
workflow pin each render that way; a
registration at a public repo renders as `exposed:` with the cause and no
remedy, since the exposure sentence says what to do.

An org family's frame then says whether **this checkout's repo is
granted** the pool, when the repo is of the pool's org: `✓ granted:
d3mlabs/plans is selected into group ai-flow`, `✓ granted: group
ai-orchestrator is open to every d3mlabs repo, d3mlabs/dev among them`,
or `✗ not granted: d3mlabs/homebrew-d3mlabs is not selected into group
ai-flow — dev runner grant d3mlabs/homebrew-d3mlabs --role
d3mlabs/ai-flow:agent admits it` (by the group's name, `--group ai-flow`,
when the family is known by its pool alone). The reach is register's
fact and the grant is the repo's, so a pool reaching the right repos
through the right pins reads `✓` on the reach and `✗` on the grant when
this repo is not among them. A repo of another org gets no such line: an
org's groups select the org's own repos, and a lane is that repo's way
([Referenced roles](#referenced-roles)).

Slot facts (online,
service installed, who it runs as, no leftover hook, the jobs' token on a
Mac, the `_work` grant for agents) fold into
one line while uniform, and a deviating slot breaks out on its own ✗ line
with its directory and the findings. A red slot's remedy names both ways
out — `re-run dev runner register --role agent from
/Users/me/src/plans to repair, or dev runner unregister <dir> to retire
it` — since a slot offline on GitHub is as likely one
nobody wants anymore as one to repair; when every slot of a family is
red, the family adds `dev runner unregister <scope> retires the family`.

After the frames, in a checkout, admission is a definite fact for every
role the checkout's `dev.yml` demands — declares or references — whether
or not this host holds a slot of it. A role no family here holds gets a
line read from its pool at GitHub, since the pool's slots may be on
another host: `✓ agent: d3mlabs/plans is selected into group ai-flow at
d3mlabs (no slot of it on this host)`, or `✗ agent: d3mlabs/homebrew-d3mlabs
is not selected into group ai-flow at d3mlabs — dev runner grant
d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent admits it`; a pool
the org has not got yet names the register that makes it (`dev runner
register --role d3mlabs/ai-flow:agent on a host makes the pool, then dev
runner grant …`); a role without a group, or whose pool is another org's,
is reached through a lane alone (`dev runner register --role
d3mlabs/ai-flow:agent --repo JPDuchesne/snappy enrolls slots of it`); a
pool GitHub could not answer for reads `?`. Then the footer: `this
checkout (owner/repo) reaches: agent, orchestrator` names the roles the
repo's jobs reach — a family here whose reach admits the repo, or a pool
that is granted it — and carries the remedy for each role it does not,
`— not agent (dev runner grant d3mlabs/homebrew-d3mlabs --role
d3mlabs/ai-flow:agent admits it)`; a checkout demanding no role that
nothing here reaches is a `✗ … reaches no family — dev runner register
--repo owner/repo enrolls its build host on this host`. Last,
`posture: N slots · M facts · K drifted` sums the run.

#### --check

`dev runner status --check` prints the host frame and the posture line
alone and exits 1 when any fact is red. It is what a job runs after `dev
up` — ai-flow's dispatch job does, and puts the drift in the command's
reply — so a host whose posture is behind the running dev's contract goes
red in the next run's log rather than waiting for someone to run `status`.
Posture is `dev runner up`'s to converge, the operator's (users, sudoers,
ownership need root, and the runner user has no sudo); a job inspects it
and refuses to be quiet, and the red line names `dev runner up`. The
check's message says the same: `dev runner up` converges the host, `dev
up` the tooling.

What `--check` reads is today's host against today's contract — no stamp,
no version file — and nothing GitHub would have to be asked for: the
runner user and its login, the toolchain's owner, each job identity's
facts (its user, group memberships, the sudoers edge and the absence of a
brew edge, data root, brew locks — of an in-container identity, the
runner user's membership and the data root), the WSL systemd and
keepalive facts,
host tooling against the org Brewfile. The family frames — reach, online,
labels, the runner group — need the org token and stay the human's `dev
runner status`. Which roles are enrolled is read from each enrollment's
own records: the registration record's confined identity and recorded
checkout (its declarations, bound to the recorded repo; its references
and the record's role address are a read of GitHub and are left out),
and the `.runner` record's runner group, as for a slot GitHub has lost. A slot registered before the record
was kept is known by its group, and a repo-scoped one records no group,
so there a confined identity's user existing on the host is what brings
its facts in. Run
as the job's own identity, facts that identity cannot probe read `?`, not
`✗` — the runner user's gh login from a reader who cannot sudo as it, the
keepalive from a service without interop — and only a `✗` fails the
check. A job runs as the runner user, so it reads the login directly,
with its own `GH_TOKEN` taken out of the probe: the fact is the stored
login, the one a job without a token of its own runs on. Each red line
names its remedy: a host fact's is `dev runner up` (with which dev wrote
the slot's record, when it is not the one reading it); a slot's is the
recorded register run, as typed and from where; the tooling line's is
`dev up` as the prefix's owner —
`sudo -iu runner dev up` (outside a checkout) when that is the runner
user and the reader is not, `dev up` when the reader owns the prefix (a
Mac, a job running as the runner user).

A job nobody picks up sits at *Waiting for a runner to pick up this job…*
under a `Requested labels:` line, the same whether the runners are busy,
offline, in a group that does not admit the repo, or never enrolled; it is
cancelled after 24 hours. Check the job's labels against the org's Runners
page: an idle runner carrying every one of them, in a group that admits
the repo.

### dev runner unregister

```bash
dev runner unregister [<scope> | <dir>] [--yes]
```

Names an enrollment by scope (`d3mlabs`, `JPDuchesne/snappy` — every slot
this host has there) or by directory (one slot). The scope is the last
part of the family's frame title in `dev runner status` (`agent · 3 slots
· d3mlabs`); a directory's name says nothing reliable about its scope.
With no argument it lists this host's enrollments grouped by scope and
asks which scope or directory — the same candidates Tab completes;
`--yes` with no argument is refused, since a yes names nothing. It asks,
then stops and uninstalls the service, removes the registration with a
token minted at the enrollment's scope, and clears the enrollment files.
The runner binaries stay, so a later `register --dir` reuses the
download.

## Build hosts, cold to warm

`dev up` satisfies the lock against the host's data root and installs the
difference. The host's job is to bring a data root to the start line.

| Setup | What persists the data root | Cold | Warm |
|---|---|---|---|
| **Host provisioned from the environment's image** (a cloud worker or WSL distro baked from it) | its disk | `dev up` installs the whole lock on the host; no container | `dev up` is a probe |
| **Linux host not provisioned from it** (the box, a stock hosted runner) | its disk, at `/var/lib/dev` | `dev up` creates the root, converges docker, pulls the image, installs the lock, starts the container over the host's own root | probe on both sides |
| **Mac** | the Mac's disk, and named volumes in the colima VM for the container | `dev up` installs the darwin lock on the host, then the Linux lock inside the container's volumes | probe on both sides |
| **Self-hosted runner** (a box) | its disk | Homebrew + dev, `gh auth login`, `dev runner register` | `d3mlabs/dev/up` upgrades dev and probes; several branches stay warm at once; `dev cache gc` per job trims what no lock roots, no job holds and nothing used within the TTL. The checkout's ignored build state is warm too when the workflow checks out with `clean: false`, as dev's lifecycle workflow does |
| **Hosted runner** (GitHub larger runner) | a **checkpoint**: a custom runner image of the disk after `dev up` | `d3mlabs/dev/up` installs Homebrew + dev, then the full lock — minutes to tens of minutes | boots the checkpoint; `d3mlabs/dev/up` is a probe |

### The hosted recipe

A job converges the runner it landed on with one step, the same on a
GitHub-hosted runner and on a self-hosted box:

```yaml
steps:
  - uses: actions/checkout@v4
  - uses: d3mlabs/dev/up@main
  # the project's commands
```

Everything the step needs to know about the project is in the checkout:
`dev.yml` and the lock. Its one input, `args`, is appended to `dev up` —
the install's narrowing flags (`--group`, `--except`, `--integration`,
`--target`), for a job that must install less than the lock: a library
whose ungrouped declarations are its consumers' pins runs `with: { args:
--except project }` on a hosted runner; a job about to run one target
runs `with: { args: --target snappy-tests }` and installs what that
target's dependency closure demands ([Installing for a
target](dependencies.md#installing-for-a-target)). It runs, in order:

1. **Install Homebrew + dev**, each when the host lacks it: the Homebrew
   installer when no `brew` is on PATH or at a standard prefix; then `brew
   tap d3mlabs/d3mlabs`, `brew trust --tap d3mlabs/d3mlabs` and `brew
   install d3mlabs/d3mlabs/dev` when the prefix has no dev. Homebrew loads
   no formula from a tap its user has not trusted, and the trust prompt
   dies on a non-interactive runner, so the trust comes before the
   install. A host that already carries both — a checkpoint, a box —
   skips this step.
2. **Upgrade dev**: `brew update`, then `brew upgrade d3mlabs/d3mlabs/dev`
   — or, when the linked keg is a newer version than the tap's formula
   (the tap was pointed back at an earlier release: `dev deploy brew
   --release <previous>`), `brew reinstall` of dev and the same-tap
   dependencies that are past it, at the tap's version. A dev release
   reaches every runner on its next job, and a rollback likewise; a no-op
   when dev is current. When two slots of one box reach this step together, brew
   refuses the second (`Another `brew update` process is already
   running`); that slot retries every five seconds, up to two minutes,
   and any other brew error fails the step.
3. **Check the toolchain**: `dev` and `gh` on PATH, and `gh auth token`
   answering. A missing credential fails the job here, named, rather than
   partway through provisioning.
4. **`dev up`**: the host half (the data root, the org tooling) and the
   project half (the lock, the project's own `up:`). A cold runner
   provisions; a warm one probes and returns in seconds.

The job supplies gh's credential. On a hosted runner that is `GH_TOKEN` in
the job's `env`, a token that can read every private pin the lock names.
On a box it is the [runner user's gh login](#linux-the-runner-user), and
the job sets nothing. On a Mac it is the `GH_TOKEN` register wrote into
the [slot's `.env`](#mac-the-jobs-gh-credential), and the job sets
nothing either. That is the install's credential, and it writes
nowhere; a step that writes to the forge — the lifecycle
workflow's verbs step, where `release <version> <target>`
uploads a release's assets and `deploy gh` moves the series tag — sets `GH_TOKEN`
to the job's own token under `contents: write`, on that step alone
([lifecycle.md](lifecycle.md#where-a-verb-runs)).

#### Which verb: `dev up` or `dev deps install`

Two kinds of identity run dev inside a job, and each has one verb.

**A job's own identity runs `dev up`.** The runner user — on a hosted
runner or on a self-hosted box — owns the host it runs on: it provisions
the data root under its own sudo, converges the host tooling and installs
the lock, cold or warm, every job. The step above is this verb.

**A non-owning identity runs `dev deps install`.** A process on a host
someone else converged — the agent user ai-flow spawns inside a job, a
process inside a container the host provisioned — installs the checkout's
lock against a data root that already exists. It does no host work.

`dev deps install` run as the runner user on a cold runner fails with
`Permission denied @ dir_s_mkdir - /var/lib/dev`: the data root was never
provisioned, and this verb does not provision it. That failure calls for
`dev up`, not for a permission grant.

When copying a workflow precedent: the runner user's step is `uses:
d3mlabs/dev/up@main`. A `dev deps install` in a workflow belongs to the
agent user's step, never to the runner's.

dev ships this rule as the `two-identity-rule` skill
(`share/cursor-skills/two-identity-rule/`), linked machine-wide with
dev's other skills ([agents.md](agents.md#skills)), so an agent writing a
workflow in any adopting repo loads it before it copies a precedent.

#### The checkpoint

A hosted runner's disk does not persist across jobs, so its warmth is a
**checkpoint**: a custom runner image of the disk after `dev up`, minted
by a `main`-only job. cellbound-3d's `ci.yml` is the reference.

- **The project's jobs**: the two steps above, then the project's
  commands. A job neither knows nor declares that it runs on a
  checkpoint; on one, the install is skipped and `dev up` is a probe.
- **checkpoint**: `needs:` the project's jobs; a job-level `if:` for
  `main` and for a lock file having changed; `snapshot: <image-name>`;
  body = the same two steps → `dev cache gc` → `docker logout` → empty
  the checkout (`find "$GITHUB_WORKSPACE" -mindepth 1 -delete`). The
  captured disk holds the data root, Linuxbrew and dev, nothing else.
- **Once, by hand**: enable image generation on the runner; let `main`
  mint the first version; bind the runner to the image at `latest`
  (`PATCH /orgs/<org>/actions/hosted-runners/<id>` with
  `image_source=custom image_id=<id> image_version=latest`).

A custom image is a block image of the whole disk, takes hours to
provision and is billed for as long as it is kept, so the job runs only
when a lock moved and an hourly workflow keeps the newest Ready version
and deletes the rest. Both are in cellbound-3d's `.github/workflows/`.
