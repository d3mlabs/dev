# Runners

`dev runner` makes a machine a GitHub Actions self-hosted runner in three
acts, each its own verb: `up` converges the machine as a runner host,
`register` enrolls its slots in a role, `grant` lets a repository use the
pool those slots form. `status` reads the three facts back and names the
verb that fixes each. A fleet declares pools across hosts in one repo and
ships them as a plan ([The fleet](#the-fleet)); on a host, `plan` prints
what the plan would change and `apply` performs it through the three
verbs, and `dev deploy runners` at the fleet repo lands `apply` on every
host ([Deploying the fleet](#deploying-the-fleet)). This page also
covers how each kind of build host — workstation,
box, hosted runner — gets warm.

## dev runner

```bash
dev runner up                                   # converge this machine as a runner host (register's first step)
dev runner register --role d3mlabs/ai-flow:agent --slots 3   # enroll three slots in a role, from any directory
dev runner register --role agent                # the same role, named in the checkout that declares or references it
dev runner register                             # this repo's build host: repo scope, label = the repo name
dev runner register --labels ue-engine          # a build host with custom labels
dev runner register --org --labels ue-engine --group ue-hosted   # a human's pool at the org, in a group made in its settings
dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent   # let a repo use the role's pool, from anywhere
dev runner grant                                # from a checkout referencing one role: this repo, that pool
dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent --revoke
dev runner grant d3mlabs/homebrew-d3mlabs d3mlabs:ue-hosted             # let a repo use a human's pool, by the group's id
dev runner status                               # the host converged? slots enrolled, and where? this repo granted?
dev runner status d3mlabs:ai-flow:agent         # one family, by its id (the frame's title); any prefix of an id selects
dev runner status --check                       # the host's posture alone, no GitHub; exit 1 on drift (every job runs it)
dev runner unregister d3mlabs:ai-flow:agent     # a family by its id — or a slot (…:agent:2), or everything at a scope (d3mlabs)
dev runner unregister ~/actions-runner          # … or one slot by its directory (Tab completes ids and dirs)
dev runner join d3mlabs/fleet --as jpd-mbp      # this host joins the fleet under that name: its management slot, run as you (--replace takes a held name over)
dev runner plan fleet-2.4.0.zip                 # what the fleet's plan would change here — enroll, amend, retire, by slot; nothing written
dev runner apply fleet-2.4.0.zip                # make this host what the plan declares, one slot at a time, draining each first
dev runner apply fleet-2.4.0.zip --wait 1800    # give a busy slot up to 30 minutes to finish its job
```

Enrollment is a machine fact, not a repo one: nothing is recorded in
`dev.yml` or any inventory file. Labels live on GitHub; the scope and the
runner group live in the runner directory's own `.runner` record; the run
that enrolled a slot lives in its `.dev-registration` record. `dev runner
status` reads them all back.

#### Family ids

Every family of slots on a host has an **id**, `<scope>[:<group>]:<role>`,
and every slot of it the id with its ordinal, `…:<role>:<n>`:

```text
d3mlabs:ai-flow:agent          # an org family: org, runner group, role
d3mlabs:ai-flow:agent:2        # its second slot
d3mlabs:Default:build-host     # a human's pool at the org, in GitHub's Default group
JPDuchesne/snappy:build-host   # a repo family: repo, role — a repo's slots join no group
d3mlabs/cellbound-3d:agent:1   # the first slot of a lane at a repo
```

A scope with a `/` is a repo and the next segment is the role; a scope
without one is an org and the next segment is its runner group (an org
runner is always in one — `Default` at minimum), then the role. The id is
the title of the family's frame in `dev runner status`, and the argument
`status`, `unregister` and `grant` take back: every prefix of an id
selects what it covers — `d3mlabs` every family at the org,
`d3mlabs:ai-flow` every family in the group, `d3mlabs:ai-flow:agent` the
family, `d3mlabs:ai-flow:agent:2` one slot — and Tab completes them
offline from the host's records. The id names where the slots *are*:
a slot GitHub holds in `Default` while its role declares `ai-flow` reads
under `d3mlabs:Default:agent`, red, with the register that places it. An
id is not a [role address](#role-addresses): the address
(`d3mlabs/ai-flow:agent`) says where a role is declared, the id where
its slots are enrolled; `register --role` takes the address, the other
verbs the id.

### Roles

A registration declares the **role** its runners play. The labels, the
runner group, the identity the jobs run as, the scope, the runner name
and the directory all derive from it. dev has two **builtin** roles,
declared by no project: the **build host**, the unconfined runner a
repo's own jobs build on, and the **agent**, the confined slot `dev
agent run` and `dev plan build-node` run in. A builtin's labels are the
operator's or the pool's to give — `--labels` at register, `labels:` in
the [pools file](#the-pools-file) — since nothing declares them. Every
other role is declared by a project's `dev.yml` and has an
[address](#role-addresses), `owner/repo:name`, it can be named by from
any directory or [referenced](#referenced-roles) by from another
project's `dev.yml`. A declared role may carry a builtin's name; it is
still the project's role, told from the builtin by its address.

| Role | Labels | Group | Jobs run as | Scope |
|---|---|---|---|---|
| build host (bare `register`, `--labels`, or `--role build-host --labels`) | the repo's name, or the `--labels` set | none, or a human-made `--group` with `--org` | the enrolling user | the repo; `--org --labels` makes a human's pool at the org |
| agent (`--role agent --labels`) | the `--labels` set | none, or a `--group` with `--org` | `ai-agent` ([Confined identities](#confined-identities)) | the repo (`--repo` from no checkout); `--org --labels … --group` makes the pool at the org |
| a declared role (`--role <name>` in its checkout, `--role owner/repo:<name>` anywhere) | as declared | `group:` when declared — a group the fleet made and pins ([The pools file](#the-pools-file)); the role pins nothing | `ai-agent` when `confined: true`, else the enrolling user | the declaring project's org, in the group, when the role declares one; the repo otherwise |
| a referenced role (`--role <name>`, `from:` in dev.yml) | as the declaring project declares them at the series this repo's lock pins it at | none | `ai-agent` when the declaring project says `confined: true`, else the enrolling user | the repo |

`dev runner status` prints a builtin's role as `role: agent (builtin)`
or `role: build-host (builtin)`; a slot's record names the builtin
(`role: agent`, no address — a build host's names no role) and `status`
holds it against no declaration, since there is none to drift from.

A repo declares its roles in `dev.yml`:

```yaml
runner_roles:
  ue-farm:                   # this repo's own fleet: repo-scoped, custom labels
    labels: [ue, gpu]
  agent:                     # an org role: a confined work step, in the fleet's ai-flow group
    labels: [ai-ask, ai-edit, ai-split, ai-build, ai-learn]
    group: ai-flow
    confined: true
```

| Key | Meaning |
|---|---|
| `labels` | Required. The labels the role's runners advertise. |
| `group` | The runner group the role's slots join at the org: a name, or `{ name: <name>, visibility: selected \| all }` (`selected` by default). The group must exist — it is its owner's to make, and what it pins is its owner's ([Runner groups](#runner-groups)). Read for one release, with a notice: where a role's slots go — the group and its visibility — is the fleet owner's fact, declared in the fleet repo's pools file ([plans#105](https://github.com/d3mlabs/plans/issues/105)); a role says what its jobs need. |
| `workflows` | Retired: a role pins nothing. Which workflows may use a group's runners is the group owner's, declared as `workflows:` under the group in the fleet repo's pools file ([The pools file](#the-pools-file)). Read as nothing for one release, with a notice naming the pools file; then refused. |
| `confined` | `true` when the role's work step runs as a separate non-admin identity rather than the enrolling user. The identity is `ai-agent` on every host ([Confined identities](#confined-identities)). `false` (the default) runs jobs as the enrolling user. The retired `job_identity:` key is refused when the dev.yml is read, naming `confined: true`. |

`--role x` that nothing declares is refused naming the three ways to
state a role: declare it, reference it, address it. `--role x --labels
y` is refused too; the role's labels are its declaration. The builtins
are the exception both ways: `--role agent` alone, declared by nothing,
is refused naming the `--labels` it needs, and `--role agent --labels
…` (or `--role build-host --labels …`) names the builtin whatever a
checkout declares. Where a role registers is its declaration's
([Scope](#scope)): `--org` beside a declared role is refused — a grouped
role registers its org pool without the flag, and a role that declares
no group has no org to register at; a builtin, declared nowhere, takes
`--org` like a build host does.

#### Role addresses

Every declared role has an address: `owner/repo:name`, the declaring
project and the key under its `runner_roles:`. `--role` takes one from
any directory:

```sh
dev runner register --role d3mlabs/ai-flow:agent --slots 3
dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent
```

The declaration is read from that project's `dev.yml` at its **series
tag** — `v<major>` of the `VERSION` on its default branch — through `gh`,
and bound as the project's own role: its labels, its group, its
`confined:`, at the project's repo and version. A grouped role registers
the org pool it names, from wherever the command runs; a role without a
group registers at the address's repo. `--repo a/b` makes either `a/b`'s
own lane: repo-scoped at `a/b`, in the role's shape, with no group. A
project whose default branch keeps no `VERSION`, or whose series tag has
no `dev.yml` yet, is refused naming the `@ref` form.

`owner/repo:name@ref` reads the declaration at that ref instead — a
branch, a tag, a commit — for a declaration not yet released
(`d3mlabs/ai-flow:agent@main`). The role binds at the `VERSION` at that
ref. A spelling that names a repo but is not an address
(`d3mlabs/ai-flow`, `d3mlabs/ai-flow:`) is refused naming the grammar
before anything is read.

Each address costs one read of the project's `VERSION` and one of its
`dev.yml` per run, whatever asks: two roles of one project, or a
reference and a status read of the same address, share the fetch.

##### The pinned form

A role address has a second spelling, `<project>:<name>[@<version>]`
(`ai-flow:agent`, `ai-flow:agent@1.3.0`): the role as a **roles
archive** publishes it, named by the project the archive is pinned under
rather than by a repo. The fleet repo of [plans#105](https://github.com/d3mlabs/plans/issues/105)
pins a project's roles archive as a `gh` dependency (`gh
"d3mlabs/ai-flow", "^1", assets: "ai-flow-roles-*.zip"`) and reads a
role from the unpacked archive as the runner verbs read one from a
`dev.yml` at a ref: the same read type, bound to the pin's repo at the
pin's version. The two spellings name the same role — `ai-flow:agent@1.3.0`
is `d3mlabs/ai-flow:agent` at the `v1` series — and a role read either
way binds to the same address.

A roles archive holds one file per role at its root, `<name>.yml`, whose
document is the role's mapping exactly as the project's `dev.yml` spells
it under `runner_roles.<name>` — `labels:`, `confined:`;
a reference (`from:`) is not publishable, the role is the declaring
project's to publish. The same grammar, and the same refusals, read a
role file and a `dev.yml` entry. A pinned archive that publishes no file
for the name is refused naming the roles it does publish; a pin that is
not a `gh` pin of the named project, or one without a `repo`, is refused
naming the pin form.

The runner verbs — `register`, `grant`, `status` — read a role from its
project's `dev.yml`, not from an archive this host has no lock to find:
`--role ai-flow:agent` is refused naming the repo form,
`--role owner/ai-flow:agent`. The one reader of the pinned form is the
fleet's plan: `dev runner apply` runs `register --role ai-flow:agent` for
a family the plan declares, and the role resolves from the plan — the
labels, the confinement, the group's pins, the pin's repo and version —
rather than from GitHub. The slot's record keeps the pinned address at
the version read; on a host reading that record, `status` holds the slot
against the roles archive the record names, and prints the fleet that
holds it ([dev runner status](#dev-runner-status)).

#### Referenced roles

A repo whose jobs run on another project's role declares that fact as a
reference:

```yaml
runner_roles:
  agent:
    from: d3mlabs/ai-flow    # my runs-on is ai-flow's agent role
```

`from:` is the declaring project's `owner/repo`, and stands alone: a key
beside it (`labels`, `group`, `workflows`, `confined`) is refused naming
the key. A reference is an alias for the [address](#role-addresses)
`<from>:<name>` — `d3mlabs/ai-flow:agent` here — read at the series
this repo is on: when the repo's lock pins the declaring project (a `gh`
pin from that repo), the pin's major names the series tag the
declaration is read at — `d3mlabs/ai-flow:agent@v1` for a lock at 1.x,
the tag this repo's workflows call. A lock pinning nothing from the
project reads at the project's own series tag, as a typed address does.
A lock pinning it at a version of no series (a tag that is not a
release, a commit) is refused naming the `@ref` form, and a reference to
a project that itself references the role is refused naming the project
that declares it.

A reference says what the repo's jobs demand. Two things satisfy it, and
`dev runner status` says which is in effect:

- **A lane of the repo's own.** `dev runner register --role agent` from
  the referencing checkout enrolls slots at the repo with the referenced
  labels and `confined:`, no runner group, named `<host>-agent`, their
  jobs running the checkout. A public repo gets no lane: the register is
  refused naming the grant below ([Scope](#scope)).
- **Access to the declaring project's pool.** `dev runner grant` from the
  same checkout, with nothing else, admits the repo to the pool the
  reference names ([dev runner grant](#dev-runner-grant)). The pool
  itself is its owner's, registered by address from any directory
  (`dev runner register --role d3mlabs/ai-flow:agent`).

### dev runner up

`dev runner up` converges the machine as a runner host. It is the
operator's verb: root-owned state, rare, idempotent, headless, with no
flags. It is also the first step of `dev runner register`, and the remedy
`dev runner status --check` names when a host fact is red in a job's log.
In order:

1. **The engine**, when the checkout pins an `image`: the same step as
   `dev up`'s, sized from this repo's `engine:` hint
   ([Containers](containers.md#engine-resources)).
2. **The host rule** on Linux: the shared data root, the
   [runner user](#linux-the-runner-user), its gh login, and what that
   login can read of the checkout's lock.
3. **The WSL side**, inside a WSL2 distro: the [keepalive, systemd and
   `.wslconfig`](#wsl2).
4. **The confined identity**, `ai-agent`, when a role at hand declares
   `confined: true`: the checkout's roles (a referenced role read at its
   address, at the series the lock pins its project at) and the roles
   each enrolled slot's record names, so `up` from any directory
   re-converges what `--check` holds the host against
   ([Confined identities](#confined-identities)).

What `up` must ask for — the runner user's gh token, a WSL restart —
stops it with the command to run instead. It touches no slot: no service
is bounced, and a job running on the host runs on. Nothing is recorded;
`dev runner status` reads the same facts back.

#### Linux: the runner user

On Linux the enrollment belongs to a dedicated user, `runner`, with no
sudo, no password and no access to your home. The runner user owns the
enrollment directory, the service's identity, and the `gh` login jobs
fetch private dependencies with; you mint the registration token and
install the service unit. A job never runs with your credentials.

Nothing records the name. `up` hands brew's prefix to the runner user,
so a host whose prefix belongs to a user other than you is a host already
handed over, and its runner user is that user: up, register, status and
`up --help` read the name from the prefix's owner, and every by-hand
command they print spells it.

`up` converges in one sudo session: the shared
[data root](data-root.md#the-linux-root-is-shared), the runner user (in
groups `docker` and `dev`), Homebrew's shellenv in
`/etc/profile.d/linuxbrew.sh`, brew's prefix handed to the runner user
(jobs upgrade dev through brew, and brew has one owner), and the
deployment tap trusted by the runner user and by you (brew's trust is per
user, and your own `dev up` reads the tap's formulae as you).

Then up logs the runner user in to gh. At a terminal it asks for a
**machine user's** token — a dedicated account with read access to what
the jobs fetch, never an admin's — and hands it to `gh auth login
--with-token` on stdin; dev never stores it. Headless it prints the
command and stops: `sudo -iu runner gh auth login --with-token`.

With a checkout, up checks the runner user can reach every `gh` pin's
repo and every image's floor package, and stops while one is unreachable,
printing the grant to make. `dev runner status` reports the same as host
facts.

After the handover, package work by hand on that host is `sudo -iu runner
brew …`. Your own `dev up` in a checkout there skips the host half (dev's
self-update and the org Brewfile): it is host state the jobs converge on
their next run, and outside a checkout `dev up`'s summary says so and
names the owner. To converge it by hand — to test a release before the
next job, or to repair the box — run `sudo -iu runner dev up` outside any
checkout, the command `dev runner status` prints on its host tooling line
when the host is behind. The checkout's pins (`dependencies.rb`) are
project state nobody converges for you, so your own `dev up` installs
them through the runner user's brew, asking your password once; no
sudoers line is written for it. Without a terminal the same write runs
`sudo -n` and a refusal is reported, never prompted for. An enrollment
owned by anyone but the runner user is drift, re-enrolled as the runner
user on the next `dev runner register`.

Macs have no runner user: the service is your LaunchAgent, and the jobs'
credential is a token register writes into each slot
([Mac: the jobs' gh credential](#mac-the-jobs-gh-credential)).

#### WSL2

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
and the one restart, which is yours: `wsl --shutdown` from Windows, then
`Start-ScheduledTask -TaskName 'Start-WSL-<distro>-Runner'` (or a log off
and on) to bring the distro back under the keepalive, then `dev runner
up` again, which reads the facts back. `dev runner status` reports all of
this in the host frame.

#### Confined identities

A role declaring `confined: true` runs its work step as a separate
non-admin identity rather than as the enrolling user — the shape for a
role that runs an AI agent in jobs (ai-flow's `agent` role). The
declaration says only that the role is confined; the identity is
**`ai-agent` on every host**. Register writes the name into each slot's
`.dev-registration` (`confined_as`) and service environment; a record
naming another user is drift `dev runner status` reports on the slot's
line, and the next register rewrites. `dev runner up` converges,
idempotently and with admin prompts, when a role at hand is confined:

- a non-admin **confined identity user**, `ai-agent`, with its own home
  and no sudo;
- the **`dev` group** with both the runner user and `ai-agent` in it;
- one **sudoers edge**: runner user → `ai-agent` (`NOPASSWD:SETENV`), so
  the service spawns it. There is no edge back: the identity writes no
  brew prefix, and a drop-in still carrying an identity → owner brew edge
  is rewritten without it (`dev runner status` reports such an edge as
  drift);
- the shared **data root** (provisioned on a Mac and re-granted tree and
  all when it is not group `dev`, setgid, group-writable throughout;
  asserted on Linux), brew's lock directory as a group space, and the
  deployment tap trusted by the identity;
- on a Mac, the identity's own **colima** engine when the repo pins an
  image;
- the **agent CLI**: the configured provider's `install:` line from the
  [provider catalogue](configuration.md#agent-providers), run after the
  identities in its own frame — as the prefix owner (the runner user,
  through its sudo edge, on Linux; the operator on a Mac), since the CLI
  is host state. A host with no `agent.provider` says so and installs
  nothing. This is the one agent CLI dev installs anywhere: a laptop's
  `dev up` installs none, and `dev agent run` there refuses with the
  same line until the operator runs it.

What the identity needs beyond this is the declaring project's to
install. The per-slot half (the `_work` tree, the service environment)
is register's ([What register does](#what-register-does)).

##### Linux: the container is the identity

On a Linux host whose checkout pins an image, a confined role's identity
gets no OS user and no sudoers edge. The only engine on a Linux box is
the runner user's docker, whose socket is root-equivalent across the user
line, so a user of the identity's own could never build an image-built
repo there. The project's persistent container is the identity instead:
the dispatcher execs the agent into the checkout's container, where the
image's user carries the runner user's ids
([Inside the container](containers.md#inside-the-container)) and sees
the three mounts every build command sees — the data root, the checkout
at its own path, the Linuxbrew prefix volume — and nothing else of the
host: no docker socket, no sudo, no runner or operator home.

For such an identity `dev runner up` converges the runner user's
membership of the `dev` group and the data root's cooperative shape, and
register, per slot, the `_work` grant and a service environment saying
`AI_FLOW_AGENT_SPAWN=container` in place of the user. No brew lock
directory is shared and no tap is trusted for it. The identity's name
(`ai-agent`) still titles its facts in `dev runner status` and rides in
the registration record; nothing on the host answers to it.

A box carries both shapes at once: host-side slots for its repos that
build on the host, with their `ai-agent` user and edge, and in-container
slots for the repos that pin an image. An in-container `up` leaves the
user and the edge alone (they are the other slots'), and a slot
re-registered from one shape to the other has its drop-in rewritten and
its service bounced. `dev runner status` from such a checkout reports the
identity as the runner user's membership, the data root, and the engine
line (`in-container: …`), with no user, sudoers-edge or brew-lock line.

### dev runner register

```bash
dev runner register [--role <address>|<name>] [--slots N] [--repo <owner/repo>]
                    [--labels <set> [--org] [--group <name>]] [--dir <path>] [--name <name>] [--yes]
```

Enrolls this host's slots in a role, at the scope the role's declaration
fixes. `--role <address>` and `--org --labels` need no checkout; bare
`register` and `--role <name>` read the enclosing one.

| Flag | Meaning |
|---|---|
| `--role` | What the slots are for: an [address](#role-addresses), `owner/repo:<name>[@ref]`, or a name this checkout's `dev.yml` declares or [references](#referenced-roles). Default: this repo's build host. |
| `--slots N` | How many jobs this host runs at once at this scope: N runners, `<name>`, `<name>-2` … Default: what is enrolled, else 1. |
| `--repo a/b` | Enroll `a/b`'s own lane instead of the enclosing checkout's: the slots are `a/b`'s, in the role's shape, at the repo. For a repo that declares nothing; a repo that runs on another project's role declares the lane as a reference and registers from its own checkout. |
| `--labels` | A build host with these labels instead of the repo's name. |
| `--org` | With `--labels`: a human's pool at the checkout's org instead of the repo's build host, in `--group` (`Default` without it). A declared role needs no scope flag; its scope is its declaration's. |
| `--group` | With `--org --labels`: the runner group the pool joins, made once in the org's settings. A declared role's group is its own. |
| `--dir`, `--name` | Slot 1's directory and runner name; further slots are `-<n>` of each. `--dir <an existing dir>` re-enrolls that dir in place, its `_work` kept ([The `_work` tree](#the-_work-tree)). |
| `--yes` | Answer yes without asking: retire superseded enrollments and surplus slots. |

#### What register does

1. **`dev runner up`**, with the registered role's confinement among the
   roles at hand, so a host already converged has nothing left for
   register to refuse.
2. **The enrollment.** An existing enrollment at the scope has its labels
   amended in place on GitHub; re-running is the no-op and the drift
   repair. Only a scope nothing serves gets the full ceremony: download,
   registration token through your `gh` auth, `config.sh --unattended`,
   service install. A repo-scoped runner whose role now registers at the
   org deregisters at its old scope first.
3. **The org-side contract**, for a grouped role: the group must exist —
   a role pins nothing, so register makes none and re-converges none;
   what a group pins is its owner's, the fleet's pools file ([The pools
   file](#the-pools-file)) — each slot placed in it, and the declaring
   project admitted to it — no other repo; every other repo's access is
   [`dev runner grant`](#dev-runner-grant). A group the org lacks is
   refused by name. (A family the fleet's plan declares is the one
   registration that carries pins, the plan's: `dev runner apply`
   creates the group as the plan pins it and re-converges a drifted one.)
4. **The confined identity's per-slot facts**, when the role is confined:
   the `_work` tree as a group space and the runner service environment —
   umask 002, `AI_FLOW_AGENT_USER`, `AI_FLOW_AGENT_GROUP`,
   `AI_FLOW_RUNNER_SLOT`, the names the dispatcher spawning the identity
   reads; an in-container slot carries `AI_FLOW_AGENT_SPAWN=container` in
   place of the user. The one service bounce register makes is this
   slot's own.
5. **The jobs' gh credential**, on a Mac
   ([Mac: the jobs' gh credential](#mac-the-jobs-gh-credential)).
6. **The retired job-started hook**, per slot: removed when a slot still
   carries one from dev 0.9.x ([What a slot runs](#what-a-slot-runs)).
7. **The registration record**, per slot: `.dev-registration` beside the
   slot's `.runner`, written as the enrollment's owner — the role's
   address, the ref it was read at and the declaring project's `VERSION`
   at that ref (`role_address: d3mlabs/ai-flow:agent`, `role_ref: v2`,
   `role_version: 1.2.4`; none of the three for a build host), the
   checkout register ran from when there was one, the repo, the scope,
   `--role` as typed, whether `--repo` was given, the confined identity
   when the role has one (`confined_as: ai-agent`), and the dev that
   wrote it. It is what `dev runner status` reads to hold the slot
   against the same declaration, and to name the run that converges it
   — the role by its address, `--repo` for a lane at another repo, the
   checkout for a lane or a build host registered from one — wherever
   status runs. A record that names a role but no address —
   written by a dev that knew a role by `--role` as typed and the
   checkout alone — is drift on the slot's line, and the recorded run
   rewrites it; a build host's record names neither, and is not.

Register never takes over another runner's registration. Runner names are
unique per scope; a name held by a registration that is not this family's
own is refused, naming the holder — pass `--name` to enroll beside it.

Two states make register stop and ask before enrolling fresh (`--yes`
answers; headless the answer is no, and the by-hand `dev runner
unregister <dir>` lines are printed): more than one local enrollment for
the scope, or GitHub listing the runner offline.

Your `gh` login is probed first, before sudo, brew or the engine run: the
call the registration will make (the org's runner groups at the org; the
repo's runners otherwise). Refused, register names the fix, offers
`gh auth refresh -h github.com -s admin:org` (or `-s repo`) at a
terminal, and stops otherwise.

#### Scope

Scope is the declaration's, never the directory's. A role that declares a
`group:` registers at its project's org, in that group — the group
carries the workflow pin that makes an org pool safe, its owner's
([The pools file](#the-pools-file)) — whether named in
the declaring checkout (`--role agent`) or by address from anywhere
(`--role d3mlabs/ai-flow:agent`). A role without a group, and a
[referenced role](#referenced-roles), register at the repo: only that
repo's jobs land on the slots, through any of its workflows, in no runner
group (a repo has none). A **build host** — bare `register`, or
`--labels` — is the repo's too; use one when a repo needs its own
hardware or its own concurrency cap. A repo whose jobs hold the one
Unreal editor enrolls one build host and has concurrency 1 by
construction. `--repo a/b` makes any role `a/b`'s own lane, at the repo.

`--org` is a human's flag, for the one registration with no declaration
to derive from: `--org --labels <set>` makes a custom set a pool at the
checkout's org, in `--group <name>` (`Default` without it). Beside any
role it is refused. Beside a grouped role the flag says nothing the
declaration does not — the refusal names the declaration's `group:` as
the scope and says to drop the flag. Beside a reference or an ungrouped
role it contradicts the declaration, and the refusal names what was
meant: the bare form for the repo's lane, the address for the org pool,
[grant](#dev-runner-grant) for access to it. A repo's access to an org
pool is never a registration: it is [`dev runner grant`](#dev-runner-grant).

A repo owned by a **user account** has no runner groups, so there is no
org to register at: a build host and an ungrouped role register at the
repo, and a grouped role declared there is refused, since the declaration
names an org that does not exist. Declare the role without `group:` for
the repo's own slots, or move the repo into an organization.

Scope fixes the first clause of a family's reach. A registration at the
org lets a group fix which repos and which workflows reach the slots; a
registration at a repo fixes the repos to that one and leaves the
workflows open, whatever the role.

Any role registered at a **public** repo is refused. A repo-scoped
runner takes jobs from any of the repo's workflows, and on a public repo
that includes an approved fork PR's — a workflow file the fork's author
wrote. Only an org runner group can pin which workflows reach a runner,
so a public repo's runners must be org-scoped, in a pinned group. A
public repo's lane in another project's role — `--role agent` from its
checkout under a [reference](#referenced-roles), or `--repo` beside the
role's address — is refused naming that way: `dev runner grant
<owner/repo> --role d3mlabs/ai-flow:agent` admits the repo to the role's
pinned pool, from any directory.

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

#### Labels

Workflows demand labels (`runs-on: [self-hosted, <label>]`); enrollments
supply them. Three vocabularies:

- **A repo's own label**: its name as GitHub spells it, lowercased
  (`d3mlabs/cellbound-3d` → `cellbound-3d`). Bare `dev runner register`
  uses it; `--repo a/b` moves it.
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

#### Slots and names

A runner runs one job at a time. `--slots N` enrolls N runners —
`<name>`, `<name>-2`, … — each with its own directory and service and the
same labels. Re-running without `--slots` keeps the size it finds; a
smaller number lists the surplus and asks before retiring it. `dev runner
status` reports a family as one header per scope (`agent · 3 slots ·
d3mlabs`).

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

Runner names are `<host>-<role>` for declared and referenced roles
(`mac1-agent`, `mac1-agent-2`, `mac1-orchestrator`) and the bare host
name for a build host, where `<host>` is the name the host's fleet knows
it by ([The management slot](#the-management-slot)) and, on a host that
joined none, its hostname; directories are `~/actions-runner-<role>[-n]`. A family
that is already enrolled keeps the names it has; `--name` and `--dir`
override slot 1's. `--dir <an existing dir>` is the in-place
re-enrollment: the dir's service and registration are removed and
remade there, and its `_work` tree is kept
([The `_work` tree](#the-_work-tree)). Which role an enrollment plays is read from the runner
group GitHub has it in (an org slot) and its labels on GitHub — an
enrollment sharing a label with the role is the role's, so a label set
that drifted is amended in place and one with nothing in common is
another family's — or, for an enrollment GitHub has lost, from the
runner group its `.runner` record names. Never from its name or
directory.

#### Runner groups

A runner group says which repos may use an org host's slots. Labels say
what a host can do, slots how many jobs it runs at once, the group who
may send them.

- A declared role with `group:` sits in that group, which must already
  exist. A role pins nothing: which workflows may use the group is its
  owner's — the fleet's, as `workflows:` under the group in its pools
  file ([The pools file](#the-pools-file)), which `dev runner apply`
  creates and re-converges the group from. `register` from a checkout or
  by address never creates a group nor touches its pins.
- `--group <name>` is for human-made pools of build hosts (`--org
  --labels`); the group must already exist.

Registering a grouped role — from its declaring checkout, or by address —
admits the declaring project to its group, and no other repo. Every other
repo's access is its own act, [`dev runner grant`](#dev-runner-grant),
run once per adopting repo from anywhere.

**A public repository may only use a group restricted to workflows**; a
fork's pull request could otherwise run arbitrary code on the host.
Admitting a public repo to an unpinned group is refused, by `register`
and `grant` alike.

A repo's build host carries the repo's own label, which no org runner
advertises, so its jobs never pool with the org's.

#### Mac: the jobs' gh credential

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

#### What a slot runs

A slot's jobs run the checkout they are given, whatever the role. A
deployed tool among what that checkout needs — ai-flow's `dev`, say — is
a pin in the checkout's lock, and the job's own `dev up` installs it the
way it installs every other pin. A host records nothing about which
release of anything its jobs run: that is the adopter's lock's to say,
and the adopter's workflow (`uses: …@v<major>`) to carry. Who reads a
series head is [Lifecycle: the channel
contract](lifecycle.md#the-channel-contract); `dev runner` knows no head.

A slot enrolled by dev 0.9.x carries a **job-started hook** in its runner
dir (`.env` keys `ACTIONS_RUNNER_HOOK_JOB_STARTED` and `DEV_STREAM`, the
script `dev-job-started.sh`) that installed the project's head before
every job. Re-running `dev runner register` on such a slot removes the
script and the two keys and bounces the service once, so the runner
rereads `.env`; `dev runner status` names a leftover hook as a finding
until then. Nothing else in a slot's directory is dev's.

#### The enrolled runner

Bare `dev runner register` makes the repo's **enrolled runner**: repo
scope, the repo's name as label. The lifecycle verbs dispatch to it from a
machine that is not a build's environment when nothing else is named
(`--runner <label>`, then the `lifecycle.runner` setting, then the
enrolled runner, then the project's container). "Available" is read from
the Actions API each time: a runner at the repo's scope with that label,
online. Busy counts; offline does not. See
[Lifecycle](lifecycle.md#dispatch-resolution).

### dev runner grant

```bash
dev runner grant [<owner/repo>] [<org>:<group> | --role <address>] [--revoke]
```

Lets a repository use a runner group — the access an org pool gates on
— or, with `--revoke`, takes it out. Nothing on any host changes and no
slot is enrolled, so it runs from anywhere: an operator's laptop, no
checkout.

```bash
dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent   # a role's pool, from anywhere
dev runner grant d3mlabs/homebrew-d3mlabs d3mlabs:ue-hosted              # a human-made group, by its id
dev runner grant                                                         # from an adopter's checkout
dev runner grant d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent --revoke
dev runner grant d3mlabs/homebrew-d3mlabs d3mlabs:ue-hosted --revoke
```

| Flag | Meaning |
|---|---|
| `<owner/repo>` | The repository. Default: the enclosing checkout's. |
| `--role <address>` | The declared role whose group is granted: an [address](#role-addresses), `owner/repo:<name>[@ref]`, or a name this checkout's `dev.yml` declares or references. The group is the declaring project's, at its org. Default: the one role this checkout references (`from:`). |
| `<org>:<group>` | A runner group by its [id](#family-ids) — the first two segments of a family id, as `dev runner status` titles it (`d3mlabs:ue-hosted:build-host` is the family, `d3mlabs:ue-hosted` its group): a human-made pool (`register --org --labels … --group <name>`), which no `dev.yml` declares. The group must already exist and the repo must be the org's. Not with `--role`; in either order with the repo. Tab completes the groups this host's enrollments sit in. |
| `--revoke` | Take the repository out of the group's selection instead. |

Bare `dev runner grant` in an adopter's checkout is that repo's access to
the pool its one reference names: the repo defaults to the checkout's,
the role to its single `from:` reference. A checkout referencing none, or
several, is refused naming them; outside a checkout one of `--role` and
a group id is required, and the two together are refused. `--group
<name>`, the group's former spelling, is refused naming the id form
(one release).

A role's group must already exist at the declaring project's org: it is
its owner's to make — the fleet's, pinned from its pools file — and
`dev runner register --role <address>` on a host admits the declaring
project. Grant refuses a group the org does not have yet, naming both.
What the group pins is not the role's to say, so grant says no drift
and writes the access as the group stands, under the public-repo rule.
A named group the org lacks is refused naming the org's settings, where
a human makes one. A group declared `visibility: all` is open to every repo:
there is nothing to grant, and `--revoke` is refused since a selection
cannot narrow it. A role without a group has no access to grant, and a
grouped role declared by a user account's project — or a group id at a
user account — has no org to hold the group; all are refused, as is a
repo of another owner than the id's org (an org's group selects the
org's own repositories alone) and an id that is not a group's (a
family's, a slot's).

Both forms write through the same path and the same public-repo rule: a
public repository may only join a group pinned to workflows. A fleet's
group is pinned by its pools file; a human-made group is pinned only
if the human pinned it in the org's settings, so a public repo granted a
human-made group is typically refused, the refusal naming where the pin
is made.

Your `gh` login needs `admin:org` at the group's org. It is probed first,
before anything is read or written; refused, grant names the `gh auth
refresh` that widens it and offers to run it at a terminal. `dev runner
status` from the repo's checkout reads the access back.

### dev runner status

Status reads three facts, and each has one verb. The **host is
converged** — the host frame — and every red line there names `dev
runner up`. **Slots are enrolled** in a role at a scope — the family
frames — and a red slot or reach names `dev runner register`. **This
repo is granted** a pool — the `granted:` line of an org family's frame,
the lines after the frames for roles this checkout demands, and the
`reaches:` footer — and a repo that is not names `dev runner grant`.

The machine's view is framed by subject at a terminal and plain through a
pipe: one frame for the **host** — titled by the name its fleet knows it
by, with the hostname when they differ (`host: jpd-mbp (hostname Mac) ·
os: darwin · service: launchd`; a host in two fleets, `host: mac-1 in
acme/fleet, jpd-mbp in d3mlabs/fleet (hostname Mac)`), or by its
hostname when it joined none (`host: JPSFF — joined to no fleet · os:
linux · service: systemd`) — then one per **family** — this host's slots
sharing a scope, a runner group and a role — titled by its
[id](#family-ids) and its size, the id's segments named one by one on
the first line:

```text
d3mlabs:ai-flow:agent · slots: 3
  scope: org d3mlabs · group: ai-flow · role: agent · from: d3mlabs/ai-flow:agent@v1 — registered at 1.2.4, series now 1.2.6: label ai-learn added → re-run `dev runner register --role d3mlabs/ai-flow:agent` from any directory · fleet: none — declared by no fleet
JPDuchesne/snappy:agent · slots: 1
  scope: repo JPDuchesne/snappy · role: agent · from: d3mlabs/ai-flow:agent@v1 — registered at 1.2.6, series now 1.2.6, declaration unchanged · fleet: none — declared by no fleet
d3mlabs:ai-orchestrator:orchestrator · slots: 10
  scope: org d3mlabs · group: ai-orchestrator · role: orchestrator · from: d3mlabs/ai-flow:orchestrator@v1 — registered at 1.2.4, series now 1.2.6, declaration unchanged · fleet: none — declared by no fleet
d3mlabs/cellbound-3d:build-host · slots: 1
  scope: repo d3mlabs/cellbound-3d · role: build-host (builtin) · labels: cellbound-3d · fleet: none — declared by no fleet
```

The title is the argument `dev runner status`, `dev runner unregister`
and (its group prefix) `dev runner grant` take, and the one place that
says it — slot directories are named from history, and a lone family has
no sibling to be told apart from. The scope line names the scope by its
kind, so an org pool and a repo's lane are read apart rather than
inferred from a slash; an org family's `group:` is the runner group
GitHub has its slots in — the one fact that tells two families of one
role at one org apart — and a repo lane, which joins none, shows none. A
role read at an address says where (`from:`), the ref the slots were
registered at after `@`, and names both sides of the declaration the
slots are held against: the declaring project's version the record was
written at and the version the series tag reads today. When nothing
between the two moved the role — a release that touched other things —
the line says `declaration unchanged`; when something did, the line
names it (`label ai-learn added`, `label ai-ask removed`, `group
\`ai-flow\` now, slots in \`Default\``, `now confined (as ai-agent)`, `no
longer confined`) and the `dev runner register` that catches the slots
up, the same difference the facts below it count red. A record written
before dev kept the version reads `registered at an unrecorded version`
and is not red for that alone; a build host, or a role known by its
pool alone, says what its slots advertise (`labels:`) and reads no
declaration. A family a fleet holds — its record stamped by [`dev runner
apply`](#dev-runner-apply) — says so where `from:` would go: `fleet:
d3mlabs/fleet@2.4.0`, the fleet and the generation that put it there
(`@an unrecorded generation` for a record naming the fleet alone); the
plan is where its role is read from, and `dev runner plan` is what holds
it against the plan. A host carries several owners' fleets, and a
family is held against its own owner's alone — the fleet among those
the host's records name whose owner is the family's org (the org of an
org-scoped id, the repo's owner of a repo-scoped one). A family held by
no fleet, on a host no fleet of its owner deployed, reads `fleet: none —
declared by no fleet` after its clause: on JPSFF under d3mlabs/fleet
alone, snappy's families read so. On a host a fleet of its owner did
deploy, a family whose record names no fleet — enrolled by hand, or left
from before the fleet — is drift, a red line after the scope line:
`✗ declared by no fleet — d3mlabs/fleet deployed this host and its plan
does not declare d3mlabs/dev:build-host: dev runner apply <archive>
retires it, or the fleet's pools file gains it`; the other owner's
families are never flagged as that fleet's drift. An
org family whose slots sit in another group than the one its role
declares — a slot `register` has not yet placed — reads under the group
it is in, and a red line follows the scope line: `✗ declared in group
ai-flow, not Default — re-run dev runner register --role
d3mlabs/ai-flow:agent places the slots`. Every line is a fact with a
verdict (`✓`, `✗`, or `?` when GitHub could not be asked), and the box
and a Mac render the same shape.

`dev runner status <id>` shows that alone: a family's frame, a slot's
(titled by the slot's id, that slot's row alone), every family at a
scope or in a group — a group prefix (`d3mlabs:ai-flow`) opens with the
group's own frame, its selection as `grant` edits it (`✓ granted:
d3mlabs/dev, d3mlabs/plans`, `✓ open to every d3mlabs repo`, or `✗
selects no repo — dev runner grant <d3mlabs/repo> d3mlabs:ai-flow admits
one`) — then the posture of what was shown. An id nothing on this host
answers to says so, naming the families here. `--check` takes no id.

The host frame carries what is true of the machine regardless of its
slots: the runner user and its gh login with the token's expiry, who owns
the toolchain, whether that identity can read this checkout's lock
(every `gh` pin's repo, every image's floor package), the confined
identity's facts — `ai-agent`'s, when a confined family is enrolled or a
confined role is at hand and the user exists: the user, group
memberships, the sudoers edge and the absence of a brew edge, data root,
brew locks, engine (an [in-container
identity](#linux-the-container-is-the-identity) has only the runner
user's membership, the data root and its engine fact) — the WSL keepalive
and systemd facts inside a distro, and host tooling against the org
Brewfile. A host that joined a fleet ([The management
slot](#the-management-slot)) carries one line per fleet record: `✓
joined d3mlabs/fleet as jpd-mbp (management slot d3mlabs/fleet:fleet:1,
registration 41)`, or — the slot unregistered since — `✗ left
d3mlabs/fleet: no management slot d3mlabs/fleet:fleet:1 here, joined as
jpd-mbp (registration 41) — `dev runner join d3mlabs/fleet --as
jpd-mbp` rejoins`; and on Linux the operator's sudoers edge, `✓ jpd's
sudoers edge on dev's root steps (/etc/sudoers.d/dev-fleet-operator)`,
or `✗ … missing or stale`, naming `dev runner up`. The management slot's
own frame is a family's, titled `d3mlabs/fleet:fleet · slots: 1`, its
scope line naming the role as `fleet (management slot)`, the fleet, and
the operator as its `user:`.

Roles are held against their declarations, wherever status runs. A
slot's registration record names the [address](#role-addresses) it was
registered by and the series tag the declaration was read at, and the
declaration is read there again; a record from a checkout names the
checkout, and its `dev.yml` is read — its declarations bound to the
recorded repo at the checkout's series, its
[references](#referenced-roles) read at the addresses they alias, at
the series that checkout's lock pins each declaring project at. In a
checkout, the roles its own `dev.yml` declares and references are held
against too, a reference read the same way and held as the declaring
project's own role — group contract and all — so an org family is judged
from a referencing checkout as it is from the declaring one. A record
that names a role but no address lends no role — its checkout is not
read — and its slot's line is red for the missing address, the recorded
run the remedy: `re-run dev runner register --role agent from
/Users/me/src/plans` rewrites the record with the address. A slot
registered before dev kept any record, of a role no checkout at hand
declares, is known by its runner group alone: its frame is titled by the
group, its reach reads `?` with the clauses as GitHub has them, and the
line names the register by address that records it.

Every remedy names one of the three verbs, and spells a role by its
address, whatever `--role` typed: `re-run dev runner register --role
d3mlabs/ai-flow:agent from any directory` for a pool, with `--repo
owner/repo` for a lane at a repo other than the declaring one. A slot
that keeps its record adds where the run was made when that matters — a
lane or a build host registered from a checkout names it (`from
/Users/me/src/cellbound-3d`), since the checkout's engine and image pins
are the slot's; a pool's run reads nothing from one. A record that names
a role but no address keeps the name as typed, from its checkout, the
run that rewrites it ([What register does](#what-register-does)). A slot
without a record is spelled from its role and scope the same way — or,
for a build host, by its repo (`--repo`) or its labels at the org (`--org
--labels`). When the record was written by another dev, the red line
adds `registered under dev 0.9.35 (this is 0.9.37)`, which tells a
posture change in a dev release from a host that drifted on its own.

Each family frame opens with its **reach** — what GitHub lets this
family's slots run, compared with what the role expects — as one fact in
three clauses:

```text
d3mlabs:ai-orchestrator:orchestrator · slots: 2
  scope: org d3mlabs · group: ai-orchestrator · role: orchestrator · from: d3mlabs/ai-flow:orchestrator
✓ reach: jobs from every d3mlabs repo
         via d3mlabs/ai-flow/ai-commands.yml@v1, d3mlabs/ai-flow/origin-firing.yml@v1 only
         runs-on ai-orchestrator
✓ slots 1–2: box-orchestrator[-<n>] · ~/actions-runner-orchestrator[-<n>] — online · service installed · runs as runner
```

The mechanism behind the reach — the group's name, its visibility, its
workflow pins, a repo registration — is printed only under a ✗, as the
`cause:` line, with the remedy when a clause drifted. A build host
sitting in the unpinned `Default` group and a grouped role whose group
lost its workflow pin each render that way; a registration at a public
repo renders as `exposed:` with the cause and no remedy, since the
exposure sentence says what to do.

An org family's frame then says whether **this checkout's repo is
granted** the pool, when the repo is of the pool's org: `✓ granted:
d3mlabs/plans is selected into group ai-flow`, `✓ granted: group
ai-orchestrator is open to every d3mlabs repo, d3mlabs/dev among them`,
or `✗ not granted: d3mlabs/homebrew-d3mlabs is not selected into group
ai-flow — dev runner grant d3mlabs/homebrew-d3mlabs --role
d3mlabs/ai-flow:agent admits it` (by the group's id, `d3mlabs:ai-flow`,
when the family is known by its pool alone). The reach is register's
fact and the grant is the repo's, so a pool reaching the right repos
through the right pins reads `✓` on the reach and `✗` on the grant when
this repo is not among them. A repo of another org gets no such line: an
org's groups select the org's own repos, and a lane is that repo's way
([Referenced roles](#referenced-roles)).

Slot facts (online, service installed, who it runs as, no leftover hook,
the jobs' token on a Mac, the `_work` grant for confined roles) fold into
one row keyed by the slots' ordinals while uniform — `✓ slots 1–3:
JPSFF-ai-ask[-<n>] · ~runner/actions-runner-ai-ask[-<n>] — online · …`,
the names and directories folded to their shape (slot 1 bare, slot n
`-<n>`), listed when they are not one base's — and a deviating slot
breaks out on its own ✗ row keyed by its ordinal, `✗ slot 2:
JPSFF-ai-ask-2 · ~runner/actions-runner-ai-ask-2 — …`, with the
findings. A slot still carrying the
job-started hook ([What a slot runs](#what-a-slot-runs)) breaks out with
`job-started hook left from dev 0.9.x (dev-job-started.sh)`; on a Mac, a
slot whose `.env` carries no `GH_TOKEN` breaks out with `jobs have no gh
credential`; the next `dev runner register` fixes both. A red slot's
remedy names both ways out — `re-run dev runner register --role
d3mlabs/ai-flow:agent from any directory to repair, or dev runner
unregister d3mlabs:ai-flow:agent:2 to retire it` — the slot's id — since a slot
offline on GitHub is as likely one nobody wants anymore as one to
repair; when every slot of a family is red, the family adds `dev runner
unregister d3mlabs:ai-flow:agent retires the family`, its id.

After the frames, a runner directory holding the binaries and no
enrollment that no family names as one of its slots is an **orphan**,
one red line each with its size and the two things to do with one:

```text
✗ orphaned runner dir /home/runner/actions-runner-JPSFF-ai-ask (1.3 GiB): binaries and no enrollment, named by no family — delete it (`sudo -u runner rm -rf /home/runner/actions-runner-JPSFF-ai-ask`), or `dev runner register --dir /home/runner/actions-runner-JPSFF-ai-ask …` re-enrolls it in place, its _work kept
```

A further slot's directory beside an enrolled
slot of the same stem — mid-`register`, or kept for the next `--slots N`
— is the family's, not an orphan; `--check` reports none (nothing runs
on a directory nothing is enrolled in). The size is read as the
directory's owner, `?` when this account cannot ask; a directory holding
a file of another owner (a job's) is deleted as root, and the remedy says
so (`sudo rm -rf …, files of another owner in it`).

Then, in a checkout, admission is a definite fact for every
role the checkout's `dev.yml` demands — declares or references — whether
or not this host holds a slot of it. A role no family here holds gets a
line read from its pool at GitHub, since the pool's slots may be on
another host: `✓ agent: d3mlabs/plans is selected into group ai-flow at
d3mlabs (no slot of it on this host)`, or `✗ agent: d3mlabs/homebrew-d3mlabs
is not selected into group ai-flow at d3mlabs — dev runner grant
d3mlabs/homebrew-d3mlabs --role d3mlabs/ai-flow:agent admits it`; a pool
the org has not got yet names its owner as the one who makes it, then the
register that admits (`the pool is its owner's to make (the fleet's pools
file pins it, plans#105), then dev runner register --role
d3mlabs/ai-flow:agent on a host admits d3mlabs/ai-flow and dev runner
grant … this checkout`); a role without a group, or whose pool is another org's,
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
Posture is `dev runner up`'s to converge, the operator's; a job inspects
it and refuses to be quiet, and the red line names `dev runner up`. The
check's message says the same: `dev runner up` converges the host, `dev
up` the tooling.

What `--check` reads is today's host against today's contract — no stamp,
no version file — and nothing GitHub would have to be asked for: the
runner user and its login, the toolchain's owner, each confined
identity's facts (its user, group memberships, the sudoers edge and the
absence of a brew edge, data root, brew locks — of an in-container
identity, the runner user's membership and the data root), the WSL
systemd and keepalive facts, host tooling against the org Brewfile. The
family frames — reach, online, labels, the runner group — need the org
token and stay the human's `dev runner status`. Which roles are enrolled
is read from each enrollment's own records: the registration record's
confined identity and recorded checkout (its declarations, bound to the
recorded repo; its references and the record's role address — and so
the `from:` line's registered-at against series-now — are a read of
GitHub and are left out), and the `.runner` record's runner group. Run
as the job's own identity, facts that identity cannot probe read `?`, not
`✗` — the runner user's gh login from a reader who cannot sudo as it, the
keepalive from a service without interop — and only a `✗` fails the
check. A job runs as the runner user, so it reads the login directly,
with its own `GH_TOKEN` taken out of the probe: the fact is the stored
login, the one a job without a token of its own runs on. Each red line
names its remedy: a host fact's is `dev runner up`; a slot's is the
recorded register run, the role by its address; the tooling line's is
`dev up` as the prefix's owner — `sudo -iu runner dev up` (outside a
checkout) when that is the runner user and the reader is not, `dev up`
when the reader owns the prefix (a Mac, a job running as the runner
user).

A job nobody picks up sits at *Waiting for a runner to pick up this job…*
under a `Requested labels:` line, the same whether the runners are busy,
offline, in a group that does not admit the repo, or never enrolled; it is
cancelled after 24 hours. Check the job's labels against the org's Runners
page: an idle runner carrying every one of them, in a group that admits
the repo — or run `dev runner status` from the repo's checkout, whose
footer says which of the two is missing.

### dev runner unregister

```bash
dev runner unregister [<id> | <dir>] [--yes]
```

Names what to remove by [id](#family-ids) — the id is the frame's title
in `dev runner status`: a family (`d3mlabs:ai-flow:agent`, every slot of
it), one slot (`d3mlabs:ai-flow:agent:2`), every family in a group
(`d3mlabs:ai-flow`) or at a scope (`d3mlabs`, `JPDuchesne/snappy`) — or
one slot by its directory (`~/actions-runner-agent-2`; a directory's
name says nothing reliable about what is enrolled in it). Enrollments
under the runner user's home are found as under the operator's, and
each is torn down as its owner. With no argument it lists this host's
enrollments — by scope, then family with its slot count, then each slot's
id with its name, directory and service — and asks which id; the same
ids Tab completes, offline. `--yes` with no argument is refused, since a
yes names nothing. An id nothing here answers to is refused naming what
this host holds; a slot id two directories hold (an enrollment moved by
hand) is refused naming the directories. It asks, then stops and
uninstalls the service, removes the registration with a token minted at
the enrollment's scope, clears the enrollment files (`.runner`,
`.credentials`, `.service`, `.dev-registration`), and removes the slot's
`_work` tree — saying first, per slot, what the tree held and its size
(`Removing ~/actions-runner-snappy/_work: the build cache — the job
checkout and its build state, warm only at this path (3.2 GiB)`), with
`--yes` too. The tree is removed as the slot's owner; one holding a file
of another owner (a job's) is removed as root, and the line says so
(`…, files of another owner in it: as root`). The runner binaries stay, so a later
`register --dir` reuses the download; `dev runner status` lists the
directory as an orphan until something does.

#### The `_work` tree

`_work` is the Actions runner's job workspace in each slot's directory:
the job checkout (`_work/<repo>/<repo>`), `_temp`, `_tool`, `_actions`.
What it holds depends on the family. An agent slot's is scratch — the
identity's durable state is its own (ai-flow's persistent workspaces
under its home, the data root). A build host's is the build cache: the
repo's workflow checks out with `clean: false` and keeps its build state
in the job checkout (snappy's `Intermediate/`, cellbound-3d's `Saved/`),
tens of minutes to hours of state bound to its absolute path
([dev#756](https://github.com/d3mlabs/dev/issues/756)), so it is warm
only in place.

Two verbs meet it. `unregister` removes it with the enrollment, loudly.
`register --dir <its dir>` re-enrolls the directory in place and keeps
it — the one warm path, and how a slot is re-enrolled or renamed
(`--name`) without losing its build: never `unregister` then `register`,
and never an `mv` of `_work` elsewhere, which is cold for the same
reason.

## The fleet

A **fleet** is the runner pools an owner runs, declared in one repo and
shipped as a plan ([plans#105](https://github.com/d3mlabs/plans/issues/105)).
The fleet repo holds a **pools file**, a `dependencies.rb` pinning the
roles archive of every project whose roles its pools name, a `VERSION`,
and one target built by dev's `fleet` builder:

```yaml
targets:
  fleet:
    builder: fleet                          # or { fleet: { pools: fleet/pools.yml } }
```

`dev build fleet` reads the pools file, joins each pool with the role its
lock pins, and writes the **plan** — one file, `plan.yml` — into the
stage. `dev release` ships it as any target's archive; on a host, [`dev
runner plan`](#dev-runner-plan) prints what the plan would change there
and [`dev runner apply`](#dev-runner-apply) performs it. Every refusal
below lands at build, naming the pool and the line to fix, so a fleet
never ships a plan a host would refuse.

A host carries several owners' fleets — JPSFF carries d3mlabs's pools
and JPDuchesne/snappy's, each declared in its owner's fleet repo — and a
fleet's plan speaks for its owner's families alone: a family whose id is
scoped to the fleet's owner (the org of an org-scoped id, the repo's
owner of a repo-scoped one, compared as GitHub does, case-blind), and a
family whose record is stamped with the fleet, whatever its scope. Every
other family on the host is another owner's: `plan` and `apply` neither
retire nor amend it and name it once as whose it is; `status` holds it
against its own owner's fleet. The owner places its own families, so a
pools file placing a family of another owner's scope is refused at
build: a lane at another owner's repo is that owner's to declare —
cellbound-3d's lane is d3mlabs/fleet's, snappy's is JPDuchesne/fleet's.

A host becomes a fleet's by [`dev runner join`](#the-management-slot):
the fleet names it, and its **management slot** — the one runner through
which the fleet's deploy lands `apply` — is enrolled at the fleet repo.

### The management slot

```bash
dev runner join <owner/fleet> --as <name> [--replace]
```

A fleet's deploy reaches its hosts through GitHub: one job per host,
landing on a runner only that host carries. That runner is the host's
**management slot** for the fleet — the family `<owner/fleet>:fleet`,
one slot (`d3mlabs/fleet:fleet:1`), enrolled at the fleet repo with the
labels `fleet`, which the deploy's `runs-on` demands, and `host-<name>`,
which says which host; the fleet repo's runners, read by their
`host-<name>` labels, are the fleet's list of its hosts. Its service
runs as **you, the operator** — the identity that converges the host —
since what the deploy runs there is `dev runner apply`, whose `register`
is `dev runner up`'s work: on a Mac the per-user LaunchAgent, on Linux a
system unit with you as its user. Never the runner user, never a job
identity: neither may do what `up` does.

`--as <name>` is the name the fleet knows this host by — the key its
share of every plan sits under, the pools file's `hosts:` entry. It is
required: a host is named by its fleet, never by its hostname, which the
fleet does not read. A name is a GitHub label (letters, digits, `-`, `_`
and `.`), since the slot advertises it; the pools file refuses a
`hosts:` key that is not one, naming the line. From the join on, `dev
runner plan`, `apply` and `status` name the host by it, and `register`
names the slots it enrolls from it (`<name>-agent`, not
`<hostname>-agent`).

Join runs in this order, and stops at the first refusal:

1. Your gh login is probed at the fleet repo (its runners, a repo
   admin's capability); refused, it offers `gh auth refresh -h github.com
   -s repo` as `register` does.
2. The name is checked against the fleet repo's runners: a runner
   carrying `host-<name>` under a registration that is not this host's
   own is refused naming it — its runner name, id, status and labels
   (GitHub keeps no last-seen time on a runner); `--replace` removes each
   such registration and goes on. This host's own registration under the
   name is a re-join, which proceeds in place.
3. The slot is enrolled: `~/actions-runner-fleet-<owner>-<repo>`, the
   runner named `<name>-fleet`, `svc.sh install <you>` on Linux.
4. On a Mac, the slot's jobs get the gh credential ([Mac: the jobs' gh
   credential](#mac-the-jobs-gh-credential)) — the LaunchAgent cannot
   read your login keychain. On Linux, you gain a **sudoers edge**:
   `/etc/sudoers.d/dev-fleet-operator` lets you run, without a password,
   exactly dev's own root steps — the commands `dev runner up` runs as
   root (`useradd`, `install`, `visudo`, `systemctl`, `apt-get`, …, by
   their Debian paths), each enrollment's `svc.sh`, and anything as the
   runner user — so `apply`'s `register` can open `up`'s sudo session
   from a service with no terminal to ask on. `dev runner up` converges
   the edge on every host that keeps a fleet record, and `dev runner
   status` reads it back as a host fact. The edge is as wide as root; it
   exists for the operator alone.
5. The job's session is tried: `dev --version` (this dev's own `bin/dev`)
   and `gh auth status`, under `env -i` with exactly what the service
   gives a job — the PATH `config.sh` captured in the dir's `.path`, the
   dir's `.env`, your HOME. Either failing, join does not finish, naming
   the one and the OS's remedy: on a Mac, `GH_TOKEN` in the slot's
   `.env`; on Linux, a gh login stored in your
   `~/.config/gh/hosts.yml` (a keyring-backed login is unreadable from a
   unit).
6. The slot's record (`.dev-registration`: role `fleet`, the fleet, no
   generation) and the host's **fleet record** are written:
   `$XDG_CONFIG_HOME/dev/fleets/<owner>--<repo>.json`
   (`~/.config/dev/fleets/` by default), naming the fleet, the name, the
   slot's registration id and the time.

```text
✓ jpd-mbp joined d3mlabs/fleet: d3mlabs/fleet:fleet:1 (jpd-mbp-fleet, registration 41) runs as jpd — the fleet's deploy applies its plan here
```

The management slot is the deploy's hands, not a family the plan
declares: no pool names it (a pools file declaring a `<owner/fleet>:fleet`
pool is refused naming the line), `plan` and `apply` observe it and never
enroll, amend or retire it, and `apply` never stamps its record. `dev
runner unregister <owner/fleet>:fleet:1` leaves the fleet as it removes
any slot; the fleet record stays, and `status` names the fleet the host
left. Two fleets on one host are two joins — two slots, two records, a
name per fleet.

### The pools file

The file is a mapping nested by [family id](#family-ids): an org's pools
sit under `<org>: <group>: <role>:`, a repo's under `<owner/repo>:
<role>:`. Each leaf is one **pool** — where the owner runs slots for a
role — a group carries, beside its pools, the workflows it admits, and
the `hosts:` block at the top level declares every machine the pools
name, with its facts.

```yaml
d3mlabs:                              # an org: its pools sit in runner groups
  ai-flow:                            #   a group
    workflows:                        #     the callers that may use its runners
      - ai-flow: .github/workflows/ai-commands.yml    # a workflow of a project the lock pins
      - dev: .github/workflows/dev-plan-body.yml      # one of dev's own
    agent:                            #     a role → the pool d3mlabs:ai-flow:agent
      role: ai-flow:agent             #       read from the roles archive the lock pins as `ai-flow`
      repos: [d3mlabs/dev, d3mlabs/plans]   # the group's selection
      hosts: { JPSFF: 3, mac1: 1 }    #       slots per host
  agents:
    agent:                            #     dev's builtin agent → the pool d3mlabs:agents:agent
      role: agent                     #       the builtin by name: read from no archive
      labels: [ai-build, ai-ask]      #       its labels are the pool's to give
      repos: [d3mlabs/dev]
      hosts: { JPSFF: 2 }
  ue-hosted:
    build-host:
      labels: [ue-hosted, win64]      #       dev's builtin build host: a human-made pool
      visibility: all                 #       every repo at d3mlabs may use the group
      hosts: { JPSFF: 1 }
d3mlabs/cellbound-3d:                 # a repo: its pools join no group
  build-host:
    labels: [cellbound-3d]
    hosts: { JPSFF: 1 }
hosts:                                # every host a pool names
  JPSFF: { wsl_memory: 48GB }         #   its facts, as .wslconfig spells them
  mac1: {}                            #   a host with none
```

| key | type | required | default | meaning |
|---|---|---|---|---|
| `role` | `<project>:<name>`, or a builtin's name | one of `role`, `labels` (both for a builtin) | — | `<project>:<name>` is a **pinned** role: read from the roles archive the lock pins under `<project>` ([The pinned form](#the-pinned-form)). No `@<version>`: the version is the lock's. `agent` or `build-host` is one of dev's [builtins](#roles), read from no archive, with `labels:` beside it. Either way `<name>` is the pool's key — a pool's key is its role's name, the family's role segment on every host. |
| `labels` | list of labels | one of `role`, `labels` (both for a builtin) | — | A builtin's labels, which nothing declares. Alone, the **build host**: a human-made pool, what `register --org --labels … --group …` declared by hand, keyed `build-host`. With `role: agent`, dev's confined agent, keyed `agent`. Not beside a pinned role, whose labels are its own. |
| `repos` | list of `owner/repo` | no | none | The repos the pool's runner group selects, each of the pool's org. Not for a repo-scoped pool (its runners reach that repo alone) nor beside `visibility: all` (no selection to write). |
| `visibility` | `selected` \| `all` | no | `selected` | The runner group's visibility. Every pool in one group says the same. Not for a repo-scoped pool. |
| `hosts` | map of host → slots | yes | — | Which hosts carry the pool, with how many slots each (1 or more). Every name has a line under the top-level `hosts:`. |

One key sits beside the pools, under the group rather than in a pool:

| key | type | required | default | meaning |
|---|---|---|---|---|
| `workflows` | list of `<project>: <path>` | no | none | The **admitted workflows** of the group — the only callers that may land jobs on its runners, as GitHub's "selected workflows" pins them. `<project>` is a project the lock pins (`ai-flow`, its `gh` row in `dependencies.rb`), or `dev` — the dev building the plan; `<path>` is under that project's `.github/workflows/`. The build derives each entry's ref from the pinned version: the **series tag**, `v<major>` — a lock pinning ai-flow at `1.3.0` writes `d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v1`; `dev` at `0.9.x` writes `…@refs/tags/v0`. A group with no `workflows:` is an **unpinned** group, which no public repo may be selected into. Only under a group with a pool in it; each entry once. |

Admission is the group's, not a role's: a role says what its jobs need
([Roles](#roles)), the pools file says who may send them. A workflow
named here is admitted at the series the fleet is locked on, so a
caller's `uses: …@v1` matches the pin GitHub holds, and a lock moving to
the next major moves every pin with it at the next build.

A host's key is the name the fleet knows it by — what its `dev runner
join --as <name>` recorded ([The management slot](#the-management-slot))
— a GitHub label: letters, digits, `-`, `_` and `.`. Its line carries its
facts: `wsl_memory: <size>` for the WSL VM's memory on a Windows host
(the `.wslconfig` ratchet of
[plans#95](https://github.com/d3mlabs/plans/issues/95)), `{}` for none. A
host declared and named by no pool is a host of the fleet the plan
leaves empty.

What one pool cannot say — a `role:` with a version or of another name
than its key, a builtin under another key (`labels:` alone under a key
other than `build-host`, `role: agent` under one other than `agent`),
`role: agent` without `labels:`, `labels:` beside a pinned role,
`repos:` or `visibility: all` at a repo, a repo of another owner, a
pool on no host, a `workflows:` entry whose path is not under
`.github/workflows/`, a pool keyed `fleet` (the management slot, which
`join` enrolls) — and what pools cannot say together — a host under no
`hosts:` line, a `hosts:` key that is not a label, one id twice, one
group with two visibilities, a `workflows:` under a group no pool is in
or naming one workflow twice — is refused when the file is read.

### What the build refuses

The join adds what the file alone cannot know:

| refusal | what to fix |
|---|---|
| a scope of another owner than the fleet repo's (`JPDuchesne/snappy:` in d3mlabs/fleet's pools file): `` `JPDuchesne/snappy:` places families of JPDuchesne's scope, and this pools file is d3mlabs's `` | an owner places its own families: declare the lane in that owner's fleet, or drop the key. The owner is the fleet repo's, read from the checkout's `origin` |
| `role: ai-flow:planner` and the pinned archive publishes no `planner` | the pool's `role:`, or the pin (`dev deps update` after the project publishes it) |
| `role: tools:agent` and the lock pins no `gh` release named `tools` | a `gh "owner/tools", "^1", assets: "tools-roles-*.zip"` row in `dependencies.rb` |
| the archive is pinned but not in the store | `dev deps install` |
| `workflows: - tools: .github/workflows/x.yml` and the lock pins no `gh` release named `tools` | a `gh "owner/tools", "^1"` row in `dependencies.rb`, or `dev` for a workflow of dev's own |
| `workflows: - tools: …` and the lock pins `tools` at a version of no series (a commit, a tag that is not a release) | pin a release: a workflow's ref is the series tag of the pinned version |
| a public repo in `repos:` of a group admitting no workflow | the rule `register` holds at admit: give the group a `workflows:` naming the workflows that may use it, or drop the repo |
| no `VERSION` | a plan's generation is the fleet's version; declare one |

### The plan

`plan.yml` is what ships. `schema:` leads it: a host whose dev reads a
lower schema refuses the plan naming `dev up` on the host, never
rewriting a slot it could not read. The **generation** is the fleet —
`owner/repo`, read from the fleet checkout's `origin` remote at build —
its version, and each roles archive's pin, so a record on a host says
which fleet put it there and at which release (`fleet:
d3mlabs/fleet@2.4.0` in `dev runner status`). Per host, under the name
the fleet knows it by: its **kind** — `bare-metal`, the one kind this
dev reads (any other is refused naming it: a plan of a newer fleet) —
its **management slot**, `<owner/fleet>:fleet`, derived from the
generation (a plan naming another is refused), its facts, and the
families it carries — each by id, with its slots and its role resolved:
the labels its slots advertise, whether the work step runs confined, and
for a pinned role the address at the version read. A role with no
address is a builtin, named by the family's role segment
(`…:build-host`, `…:agent`); any other segment there is refused when
the plan is read. Per runner group, the selection and the admitted
workflows as the pools file names them, each at the series tag of its
project's pinned version (`dev`'s at the building dev's), which the
GitHub side converges.

```yaml
schema: 2
generation:
  fleet: d3mlabs/fleet
  version: 2.4.0
  roles:
    ai-flow: { repo: d3mlabs/ai-flow, version: 1.3.0 }
hosts:
  JPSFF:
    kind: bare-metal
    management: d3mlabs/fleet:fleet
    wsl_memory: 48GB
    families:
      d3mlabs/cellbound-3d:build-host:
        slots: 1
        role: { labels: [cellbound-3d], confined: false }
      d3mlabs:agents:agent:
        slots: 2
        role: { labels: [ai-build, ai-ask], confined: true }
      d3mlabs:ai-flow:agent:
        slots: 3
        role: { address: ai-flow:agent@1.3.0, labels: [ai-ask, ai-edit], confined: true }
  mac1:
    kind: bare-metal
    management: d3mlabs/fleet:fleet
    families: { … }
groups:
  d3mlabs:agents:
    visibility: selected
    repos: [d3mlabs/dev]
    workflows: []
  d3mlabs:ai-flow:
    visibility: selected
    repos: [d3mlabs/dev, d3mlabs/plans]
    workflows:
      - d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v1
      - d3mlabs/dev/.github/workflows/dev-plan-body.yml@refs/tags/v0
  d3mlabs:ue-hosted:
    visibility: all
    repos: []
    workflows: []
```

Hosts, families, groups, repos and pins are written sorted: the plan of
a pools file is the same bytes for a given lock however the file is
ordered. Nothing is asked of GitHub to build it but one fact — whether
a repo is public, and only for a repo selected into an unpinned group —
so two machines with one lock build one plan. A fleet checkout whose
`origin` is not a GitHub remote is refused at build: the generation is
named by the fleet's repo.

### dev runner plan

`dev runner plan <archive>` prints the diff between the plan and this
host, and writes nothing. The argument is the fleet's release archive as
`dev release` ships it, the stage `dev build fleet` fills, or the
`plan.yml` itself; a plan of a schema this dev does not read is refused
naming `dev up`. The host is found in the plan by the name the fleet
knows it by — its fleet record's, written by [`dev runner
join`](#the-management-slot), the key the pools file's `hosts:` block
spells; a host that never joined the plan's fleet is looked up by its
hostname, and is in no fleet's plan under it — and its enrollments are
read under the operator's home and, on the Linux rule, the runner
user's, with GitHub's record of each. One frame, titled by the
generation and the host, the management slot's line first, then one
line per transition:

```text
d3mlabs/fleet@2.4.0 on JPSFF
✓ management slot d3mlabs/fleet:fleet:1 (JPSFF-fleet) — this deploy's hands
✓ enroll d3mlabs:ai-orchestrator:orchestrator: 2 slots, role ai-flow:orchestrator@1.3.0, confined
⚠️ amend d3mlabs:ai-flow:agent in place: role ai-flow:agent@1.2.0 → ai-flow:agent@1.3.0; slots 2 → 3; record no fleet → d3mlabs/fleet@2.4.0
✗ retire d3mlabs/cellbound-3d:build-host: 1 slot (JPSFF)
✓ group d3mlabs:agents as declared
✗ group d3mlabs:ai-flow: selection lacks d3mlabs/plans; selection has d3mlabs/retired — the deployer's: `dev deploy runners` at d3mlabs/fleet
✓ d3mlabs:ue-farm:ue-farm as declared
· JPDuchesne/snappy:agent — JPDuchesne's, not this fleet's
```

The management slot is observed, never transitioned. Enrolled and as the
plan reads it — GitHub listing it under `fleet` and `host-<name>`, its
service the operator's — it is `✓ … this deploy's hands`. Absent, the
deploy has no hands here, and the line says what to do where: `✗ no
management slot for d3mlabs/fleet — `dev runner join d3mlabs/fleet` on
JPSFF, then deploy`. Behind — a label differs, GitHub no longer lists
it, or the unit runs as another user — it is `⚠️ management slot
d3mlabs/fleet:fleet:1 behind (labels fleet,host-old, not
fleet,host-JPSFF) — `dev runner join d3mlabs/fleet` on JPSFF by hand;
applying the rest`: `apply` applies the rest of the plan and leaves the
slot to a join by hand, since the slot is the very hands the apply runs
through.

A family the plan declares and nothing here holds is an **enroll**. A
family both hold is compared slot by ordinal: the slots past the plan's
count are dropped, the ordinals the plan adds are placed beside their
siblings (slot 3 in `actions-runner-agent-3`, named `<host>-agent-3`),
and what moved under the kept slots is said — the role's version against
the record, the labels against GitHub, the confinement, the group's pins
— an **amend in place**. A family matching in every respect but its
record's fleet and generation is an amend too, one that re-enrolls
nothing: `apply` stamps the record. A family enrolled here that the plan
does not declare is a **retire** when it is the fleet's — scoped to the
fleet's owner (a family enrolled by hand before the fleet is adopted, or
retired, by the first deploy), or stamped by the fleet whatever its
scope — a fleet's management slot family never is, on any host, the
plan's or not. Every other family is **another owner's**: neither retired
nor amended, named once with no verdict (`·`), since it is not this
fleet's to judge — its own owner's plan speaks for it. A runner group a
family of this host sits in is **observed**, never written from a host:
read from GitHub and held against the plan — its selection (`selection
lacks d3mlabs/plans`, `selection has d3mlabs/retired`), its pins
(`pinned to …@refs/heads/main, not …@refs/tags/v1`), its visibility, or
`absent at d3mlabs` — it reads `✓ group … as declared` or `✗ group …:
<drift> — the deployer's: `dev deploy runners` at <fleet>`. The group is
the deployer's alone ([Deploying the fleet](#deploying-the-fleet)):
`apply` converges the host under it and leaves the `✗` standing. A host
the plan does not declare reads as such — the fleet does not know it —
and `apply` refuses it rather than empty it.

### dev runner apply

`dev runner apply <archive>` prints the same diff, then performs it, one
slot at a time, through the three verbs as an operator would type them
(refusals included):

| transition | what runs |
|---|---|
| enroll a family | `dev runner register --role <address> --slots <n>` (a lane: `--repo <owner/repo>`; a human's pool: `--org --labels … --group <group>`; dev's agent: `--role agent --labels …`, then `--org --group <group>` or `--repo <owner/repo>` likewise) |
| a kept slot whose role or group moved | drain, stop its service, `dev runner register --role <address> --dir <its dir> --name <its name>` — the same dir, so its `_work` stays warm |
| a slot the plan adds | `dev runner register --role <address> --dir <dir beside its siblings> --name <name>` |
| a slot the plan drops, or a retired family's | drain, `dev runner unregister <slot id> --yes` |
| a group's drift | nothing: the `✗ group …` line stands, and the group is written by `dev deploy runners` at the fleet repo |

`register` reads the family's role from the plan ([the pinned
form](#the-pinned-form)); nothing is asked of GitHub for it. After the
transitions, every record of a family the plan declares is stamped with
the fleet and the generation — the one write an apply of a plan the host
already matches makes, and what `dev runner status` reads back as `fleet:
<owner/fleet>@<generation>`.

**Drain.** A slot that is dropped or re-enrolled is first waited for:
GitHub's `busy` flag is read every 15 seconds until it clears, for at
most `--wait` seconds (600 by default). A slot still busy at the end of
its wait is left exactly as it was and named; the rest of the plan is
applied, and the command exits non-zero naming the slots left. There is
no `--force`: a job is never cancelled from here — re-run `apply` when it
finishes. A slot the plan adds, or a family nothing holds, is not
drained: nothing runs there yet. A `register` that fails on a kept slot
has the slot's service started again before the failure surfaces, so the
slot serves as it did.

A builtin's pool at an org (a `labels:` build host or a `role: agent`
pool in a group) enrolls through `register --org`, which derives the
repo from the enclosing checkout as it does by hand: apply such a
family from a checkout of the org.

### Deploying the fleet

```bash
dev deploy runners --release 2.4.0                 # the groups at GitHub, then `apply` on every joined host
dev deploy runners --release 2.4.0 --dry-run       # the group diff, then `plan` on every joined host, each frame echoed
dev deploy runners --release 2.4.0 --wait 2h       # sit through a drain before naming a host pending
dev deploy runners --release 2.3.0                 # the rollback: the older generation, the same way
dev deploy status                                  # per host: applied at which generation, pending since, not joined, failed
dev fleet init                                     # write or refresh .github/workflows/dev-fleet.yml
```

The fleet repo declares a `runners` channel over its fleet target
([Built-in publishers](lifecycle.md#built-in-publishers)); declaring it
is what reaches dev's fleet publisher, as `gh`'s is reached — no pin:

```yaml
commands:
  deploy:
    commands:
      runners:
        desc: Converge the hosts
        targets: [fleet]
        runners: { wait: 10m }            # optional: the default watch window
```

`dev deploy runners --release <version>` ships one plan — the release's
archive, `fleet-<version>.zip` — in two halves, in order:

1. **GitHub, as the deployer.** Your gh login, with `admin:org` at the
   plan's orgs, converges every runner group the plan declares: created
   when the org lacks it, amended to the plan's visibility and pinned to
   the `workflows:` the pools file names, its selection written from
   `repos:` — each repo admitted, each selected repo the plan does not
   name excluded — one frame per group. Every refusal `register` makes
   at admit time is made here first: a public repo into a group without
   pins, a named group of another org. The group is written here and
   nowhere else: a host's `plan` and `apply` report it as observed
   ([dev runner plan](#dev-runner-plan)).
2. **The hosts.** For each host the plan declares, the fleet repo's
   runners are read for the host's management slot — the one runner
   labelled `fleet` and `host-<name>`, online or offline. A host with
   one gets one `workflow_dispatch` of the fleet repo's `dev-fleet.yml`
   with `host`, `generation`, `verb: apply`, the `asset` and a dispatch
   `id`; the run is named from them (`fleet apply JPSFF 2.4.0
   20261231T120000Z-e723`) and found by that name, since a dispatch
   returns no run id. A host with none has not joined, and is named:
   `✗ mac2: not joined — `dev runner join d3mlabs/fleet` on mac2`.

```text
┏━━ Deploying runners (live track, release v2.4.0) ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
┃ fleet (2.4.0+0123456789ab): fleet-2.4.0.zip
┃ ┏━━ group d3mlabs:ai-flow ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
┃ ┃ ✓ Re-converging runner group 'ai-flow' — drifted: pinned to d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/heads/main, not d3mlabs/ai-flow/.github/workflows/ai-commands.yml@refs/tags/v1, d3mlabs/dev/.github/workflows/dev-plan-body.yml@refs/tags/v0
┃ ┃ ✓ d3mlabs/dev may use group 'ai-flow'
┃ ┃ ✓ Admitting d3mlabs/plans to group 'ai-flow' (with d3mlabs/dev)
┃ ┃ ✓ Excluding d3mlabs/retired from group 'ai-flow' (left: d3mlabs/dev, d3mlabs/plans)
┃ ┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
┃ ✓ Dispatching apply on JPSFF
┃   https://github.com/d3mlabs/fleet/actions/runs/41
┃ ✗ mac2: not joined — `dev runner join d3mlabs/fleet` on mac2
┃ ✓ Shipping via publisher: runners
┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
```

The deploy then **watches** the runs — each re-read every 15 seconds —
for a window: `--wait <span>` (`5m`, `2h`, `90s`), the channel's `wait:`
under it, five minutes by default. It ends whole when every host
applied (receipt: `d3mlabs/fleet@2.4.0: applied on JPSFF, mac1`), and
non-zero otherwise, naming each host **pending** (`pending on mac1
(since 2026-12-31 12:00 UTC) — each applies when it is on`: a host that
is off applies when it is on, the run sits queued for it), **failed**
(with the run's page) or **not joined**. A slot busy when `apply` reaches
it is drained by `apply`'s own wait, so a deploy over a host running
long jobs is `--wait 2h`; nothing is cancelled from here, ever. What
landed is recorded either way — the GitHub Deployment carries the
fleet, the generation, the plan's pools (each its labels, its
visibility and the repos it serves: the fleet's **inventory**, which an
adopter's `dev ci lint` reads — [below](#an-adopters-runs-on-dev-ci-lint))
and per host its run — so a deploy that ended non-zero is still the
record `status` reads.

**`--dry-run`** writes nothing at GitHub: the group diff is printed as
`dev runner plan` prints it (`✓ group d3mlabs:agents as declared`, `✗
group d3mlabs:ai-flow: selection lacks d3mlabs/plans — the deployer's:
…`), and `plan` is dispatched instead of `apply` — a host's `plan` runs
on the host, so the dry run is one run per host too — with each host's
frame echoed from its run's log once it completes, and a host still
queued at the end of the window named pending.

**The job.** `dev fleet init` writes `.github/workflows/dev-fleet.yml`
into the fleet repo: a stub dev ships, in the lifecycle stub's shape
([The remote dispatch](lifecycle.md#the-remote-dispatch)), whose one job `uses:
d3mlabs/dev/.github/workflows/dev-fleet.yml@v0`, the body on dev's gh
channel's series head. The body runs on `[self-hosted, fleet,
host-<name>]` — the host's management slot and nothing else — under a
concurrency group per host that cancels nothing (an apply under way
finishes before the next begins), downloads `fleet-<generation>.zip`
from the fleet repo's release with the job's own token (`contents:
read`, the one permission), and runs `dev runner <verb>` on it as the
operator the slot runs as; the host's frame lands in the job summary.
The stub's first line is dev's marker (`# carried from dev <version> —
do not hand-edit; run `dev fleet init` to refresh`, the one grammar
every carried workflow opens with — [agents.md — The plan workflow
stub](agents.md#the-plan-workflow-stub)): `dev fleet init` rewrites a
marked copy that is not this dev's render and leaves a copy without the
marker alone, and `dev build fleet` warns of a missing or stale copy
(`⚠️ .github/workflows/dev-fleet.yml is behind the workflow this dev
ships — run `dev fleet init` and commit the update`). Steps change in
the body; nothing of a fleet's own is an edit to the stub.

**`dev deploy status`** prints, beside the channel's headline, one line
per host the last deploy named — a pending run re-read at the fleet
repo, so a host that came on since reads applied:

```text
runners  ✗ live from 0123456789ab at 2026-12-31 12:00 UTC — deploy runners did not reach every host of d3mlabs/fleet@2.4.0: …
         fleet (2.4.0+0123456789ab)
         ✓ JPSFF: applied at 2.4.0 (2026-12-31 12:03 UTC)
         … mac1: pending since 2026-12-31 12:00 UTC — applies when it is on (https://github.com/d3mlabs/fleet/actions/runs/42)
         ✗ mac2: not joined — `dev runner join d3mlabs/fleet` on mac2
         ✗ mac3: failed (failure) — https://github.com/d3mlabs/fleet/actions/runs/44
```

A store artifact is refused: each host downloads the plan from the
release, so `dev release <version>` comes first and `--release` is the
only form. The channel accepting other than one build (`targets:`
naming more than the fleet target) is refused before anything is read.
The publisher lives with the fleet's builder, diff and applier under
`lib/dev/fleet/`, dev's `fleet-integration` target shaping it for
extraction the way `xcode-integration` shapes the xcode tooling; outside
that directory it is one registry row, and a project without the
channel hears nothing of it.

### An adopter's runs-on: dev ci lint

```bash
dev ci lint          # every runs-on of .github/workflows/ against the pools of <owner>/fleet reaching this repo
```

A workflow names a label; whether a runner carrying it will ever take
the repo's jobs is the fleet's to say — the pool's labels, and the
`repos:` of its group. `dev ci lint` asks. The adopter declares
nothing: the repo is the checkout's `origin`, and its fleet is
`<owner>/fleet` — `d3mlabs/fleet` for a d3mlabs repo,
`JPDuchesne/fleet` for `JPDuchesne/snappy` — read as the current gh
login off that repo's latest `runners` deploy record, the inventory the
deploy wrote ([above](#deploying-the-fleet)). Nowhere else: a fleet
under another name, or another owner's, is not this repo's.

What the workflows ask is read from `.github/workflows/*.yml`: every
job whose `runs-on` names `self-hosted` — as a label, a list, or the
`labels:` of the group form — demands the rest of its labels
(`self-hosted`, `linux`, `macos`, `windows`, `x64`, `x86`, `arm`,
`arm64` are GitHub's, on every slot). A job on GitHub's runners asks the
fleet nothing. A job calling another repo's reusable workflow (`uses:
d3mlabs/ai-flow/.github/workflows/ai-commands.yml@v1`) demands the
labels of each role that project declares in its `dev.yml` at the ref
([Roles](#roles)): the reusable workflow's own `runs-on` is an
expression over its caller's inputs and spells none, and the project's
roles at the series are the contract its workflows run under. A local
one (`uses: ./…`) is a file of the same directory, scanned on its own.

A demand is **served** when one pool whose jobs may come from the repo
— an open pool of the owner's, or a selected one whose `repos:` name
the repo, a repo-scoped lane of the repo's own — carries every label it
names, as GitHub routes a job to one runner carrying them all. Each
demand is one line under a frame naming the fleet and its generation:

```text
┏━━ runs-on of d3mlabs/dev against d3mlabs/fleet@2.4.0 ━━━━━━━━━━━━━━━━━━━━━━━━
┃ ✓ .github/workflows/ci.yml: job build — `cellbound-3d` on d3mlabs/cellbound-3d:build-host
┃ ✓ .github/workflows/ai.yml: job commands (d3mlabs/ai-flow/.github/workflows/ai-commands.yml@v1, role agent) — `ai-ask` + `ai-edit` on d3mlabs:ai-flow:agent
┃ ✗ .github/workflows/ai.yml: job commands (…, role orchestrator) — `ai-orchestrator` is carried by pool d3mlabs:ai-flow:orchestrator of d3mlabs/fleet, which takes no job of d3mlabs/dev — ask d3mlabs/fleet to add d3mlabs/dev to the pool's `repos:`
┃ ✗ .github/workflows/render.yml: job farm — no pool of d3mlabs/fleet carries `ue` + `blender` — ask d3mlabs/fleet for one
┃ … .github/workflows/matrix.yml: job build — labels decided at run time (${{ matrix.lane }}); not checked
┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
dev: d3mlabs/dev's workflows ask for what no pool reaching it serves: …
```

A demand nothing serves ends the verb non-zero, and its line names what
to ask for: the **fleet** always, and the **pool** when one of the
fleet's carries the labels but takes no job of the repo — the remedy is
the repo's name in that pool's `repos:` in the fleet's pools file, then a
deploy — or, when no pool carries them, a pool for the label. A label
that is an expression is decided at run time; its demand is reported
and not judged. A repo whose owner has no `fleet` repo this login can
see, or whose fleet never deployed its runners (or last deployed under a
dev that recorded no inventory), is **in no fleet**: one notice, exit 0
— there is nothing to hold the workflows against, and a repo on
GitHub's runners alone is not wrong. A deploy record dev cannot read is
an error, named.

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
