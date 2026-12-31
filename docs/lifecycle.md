# The lifecycle

How `dev build`, `dev run`, `dev package`, `dev deploy` and `dev release`
act on a project's targets and channels: what each verb does, what it
leaves behind, where it runs, and what it refuses. The declarations themselves
— `targets:`, `commands: deploy:`, `commands: release:` — are in
[dev.yml](dev-yml.md#targets); the internals are in
[lifecycle-architecture.md](lifecycle-architecture.md); the design record
is
[ADR-0013](DECISIONS.md#adr-0013--the-lifecycle-model-targets-derived-builds-two-ports-a-stamped-store).

## Vocabulary

A **target** is one thing the project builds, runs or packages, named
`<declaration>[-<platform>][-<config>]`. A **declaration** is one entry
of `dev.yml` `targets:`, with the axes it varies over (`platforms`,
`configs`): sugar for declaring one target per platform × config, each
with the declaration's ports. A **build** is what `dev build <target>`
produces.

`dev build` produces a target's **stage**: the runnable, laid-out output,
whatever the toolchain calls done — Unreal's cook → stage → package uses
the word for the same thing. `dev run` builds, then executes the stage
through the declaration's `run:`, where the target is placed. `dev
package` builds, then turns the
stage into an **artifact**: the archive plus a `build-id.json` manifest,
kept in the **store** at `<data root>/artifacts/<project>/<target>/`. The
store is keyed by the project's `name:`, so one host serves every
checkout of the project.

A **check** is a target `dev test` or `dev style` is bound to through
`target:` in `dev.yml`: a declaration with a `run:` and, as a rule, no
`builder:` and `packager: none`. The verb is `dev run` over it.

A **channel** is a destination artifacts ship to, declared under
`commands: deploy:` or contributed by the lock. `dev deploy <channel>`
ships artifacts from the store on the channel's **testing** track, or
from a release on its **live** track. `dev release` cuts a tag and
attaches archives to a GitHub release; it deploys nothing.

Every channel has a **head**: what the channel answers when asked for a
series and nothing finer. `release` never moves a head; `deploy` moves
exactly one. How the destination keeps it is the channel's **head
strategy**, declared by its publisher ([The channel
contract](#the-channel-contract)).

### The stages

Each stage turns one thing into the next, through a port with built-in
forms, a script as the escape hatch, and an **identity**: the form a
declaration gets by declaring nothing, which hands the input through unchanged.

| Stage | Input → output | Built-ins | Escape hatch | Identity |
| --- | --- | --- | --- | --- |
| build | the checkout → the stage | `fleet` (a fleet's pools file and lock → `plan.yml`; [The fleet](runners.md#the-fleet)) | `builder: <command>` | no `builder:` — the checkout's tracked files are the stage |
| run | the stage → a process | — | `run: <command>` | — : a target with no `run:` is not runnable |
| package | the stage → the archive | `archive`, `as-is`, `none`, `rubygem` | `packager: <command>` | `as-is` — the one file the stage holds is the archive |
| deploy | the archive → the destination | the lock's publishers, `gh` | `run: <command>` | — |

## Naming a target

The working verbs — `dev build`, `dev run`, `dev package` — act on one
target. The shipping verbs — `dev release`, `dev deploy` — act on a
definition declared once in `dev.yml`: a release is its `release.targets`,
a channel is its `targets:`. dev never picks between two values: where a
name leaves more than one target, the verb refuses and lists them.

A working verb takes the target as its positional:

- **A full name** (`cellbound-3d-win64-release`) is the target.
- **A partial name** (`cellbound-3d-release`, `cellbound-3d`) or **no
  name** is accepted exactly when, within the verb's scope, it leaves one
  target. A declaration with no axes is its one target: `rspock`. A
  project declaring one target keeps bare `dev build` working.
- Several targets left → refused, listing them. There is no default
  target and declaration order carries no meaning.

The verb's scope is what it can act on: `run` the targets with a `run:`,
narrowed to those whose placement executes on this host when that leaves
any (so `dev run cellbound-3d-dev` on the Mac is the macos editor, on the
box the linux one); `package` the targets of a declaration without
`packager: none`; `build` every target.

There is no flag form (`--target`, `--platform`, `--config`): the name
is the one way to say which target. Two positionals are refused.

Parsing takes the longest declaration name that prefixes the input, then
an optional platform, then an optional config. A platform or config the
declaration does not have is refused, as is a trailing segment or an
unknown declaration.

| Input | Declaration `cellbound-3d` (`win64 linux64` × `dev release`) |
| --- | --- |
| `cellbound-3d-win64-release` | the target |
| `cellbound-3d-release` | refused: admits `cellbound-3d-win64-release`, `cellbound-3d-linux64-release` — unless `run`'s host narrowing leaves one |
| `cellbound-3d-linux64` | refused: admits the linux64 dev and release targets |
| `cellbound-3d-macos` | refused: the declaration has no `macos` |

Tab completion offers full target names; `run` offers only the targets
with a `run:`, `package` only the shippable ones (every declaration but
`packager: none`). Remote targets are listed like local ones: the verb
dispatches to where the target is placed.

## `dev build`

```
dev build [TARGET] [--runner L | --container]
```

Makes the target where it is placed, in three steps. First the lock:
what the target demands installs — the groups its closure names
([Edges between targets](dev-yml.md#edges-between-targets): its own
`deps:`, and along every `depends_on:` edge the dependency's `deps:` and
`exports:`, each group's platform-bound pins fetched for the platform of
the target consuming it — the exporter's along an edge), the same
install as `dev deps install --target <target>`, so a `dev build` on a
fresh box pulls the toolchain it is about to use and nothing else. Then
the edges: each target the declaration `depends_on:` — a bare name read
as the same-platform target, a qualified one as itself — is built
first, in the order declared, as `dev build
<dependency>` — so each dispatches where its own placement says, makes
its own edges in turn, installs its own closure there, and is reported
as a build of its own (`built lib → …` before `built app → …`); a
dependency reached along two edges builds twice, the builder's
incrementality being the make-like rule. Then the builder: the
declaration's `builder:` script runs at the repo root with the target in its
environment ([the build script's environment](dev-yml.md#the-build-scripts-environment))
and `DEV_STAGE` naming `<store>/<target>/stage/`. A declaration with no
edges and no `deps:` builds as it always did: the install asks for
nothing. A target with no
`builder:` has the checkout as its stage: `dev build rspock` copies the
checkout's tracked files (`git ls-files`, so nothing ignored or
untracked — `coverage/`, `vendor/`, a nested checkout — ever reaches the
stage) into the same directory, modes and symlinks kept, and
`build-id.json` records the builder as `checkout`. Which of those files
ship is the packager's question. A target with `builder: fleet` has the
plan of a fleet as its stage — one file, `plan.yml`, derived from the
repo's pools file and its lock — and `build-id.json` records the
builder as `fleet` at the plan's schema ([The fleet](runners.md#the-fleet)).

The stage is fresh before any builder runs: dev empties and recreates
the directory, so a file a previous build left is gone whether the
builder is a script or the checkout, and no script needs a `find -delete`
of its own. A toolchain's incremental state belongs in its build
directory, not the stage. A previous stage dev cannot remove stops the
build before the builder runs, naming the directory that blocks, its
owner and mode, and the user running dev — never a build on top of it.

In a [shared store](data-root.md#the-linux-root-is-shared) the stage is
written by whichever user builds — the runner user through a dispatched
job, you natively — and the next build may be the other's. dev's own
writes are group-writable; what the builder's tool writes follows the
tool (`cp -a` keeps its source's modes, a toolchain its umask), and only
the owner can change a mode. So after the builder returns, dev opens
what it wrote to the group: directories `g+rwxs`, files `g+rw`, symlinks
and entries of another owner left as they are. An entry another owner
left without the group's write bit — a builder that ran a container as
root — is what the next build's error names.

Where the script runs is decided by the target's `environment:`; see
[Where a verb runs](#where-a-verb-runs).

## `dev run`

```
dev run [TARGET] [--no-build] [--runner L | --container] [-- ARG…]
```

Builds a target, then executes its stage through its declaration's
`run:` command, where the target is placed: the editor for the fast
loop, a test harness, a server. The command runs at the repo root with
the target in its environment — `DEV_TARGET` (the declaration's name),
`DEV_PLATFORM`, `DEV_CONFIG` as the target carries them, `DEV_STAGE`
naming the stage the build left
([the build script's environment](dev-yml.md#the-build-scripts-environment))
— under the project's activation, so the locked dependencies' binaries
are on `PATH` whether the run is native, in the container or on a
runner. Everything after `--` is appended to the command, each word as
typed: `dev run snappy-steam -- -NullRHI -ExecCmds="Automation RunTests
Snappy"` hands the harness three words. `dev run` exits with the
process's status and reports nothing else of its own, so a project
command reads the run as its verdict.

`run` implies `build`, as `package` does: the target is made first,
every time, exactly as `dev build` makes it — the install of what it
demands of the lock, its `depends_on:` built, the stage emptied, the
`builder:` script or the checkout copy — then the launcher. The builder
owns its incrementality, so a rerun with nothing changed costs what the
toolchain's no-op costs. `--no-build` runs the stage as it is and
nothing of `build` runs — no install, no dependency, no builder: a
`dev run X --no-build -- a` after a `dev run X -- b` skips that no-op,
and a stage built from a tree that no longer builds still runs. Under
`--no-build` a target with no stage is refused, naming the flag and the
`dev build` that makes one. The build and the run happen in one
placement, so a run that leaves the machine crosses once with both.

Between the build and the launch, the target's **peers** are placed into
the runtime it runs in. The peers are the pins the target's archive
exports ([What ships](#what-ships)) whose integration knows where they
live in a game root — today the ficsit mods a plugin was compiled
against, which the game loads from `<game root>/FactoryGame/Mods/<Mod>/`.
The runtime is a pin of the target's closure that materialises a game
root — the `steam` depot pin's install (`~/.dev/steam/<app>/<build>/install`)
— and executes the platform this host does; a closure pinning none has
nothing to place into (the `run:` is its own runtime), and one pinning
two is refused naming them. Each peer is the pin's target for the
runtime's platform (`SML-server-linux64` into the Linux dedicated
server), extracted from the zip `dev up` cached — a zip not cached is
refused naming the `dev up --target` that fetches it. The placement is
idempotent on the pin's hash: a marker in the mod's directory records
what is there, and a run loop places a peer once per lock; a directory
holding anything else (another version, a hand-placed tree) is replaced
whole. The verb notes each peer it placed (`✓ peer SML-server-linux64
3.11.1 → …/FactoryGame/Mods/SML`, `(current)` when left as it was).
Peers are placed under `--no-build` too: they are the lock's, not the
stage's.

`dev test` and `dev style` are this verb when dev.yml names a target
under them ([Checks that run a target](dev-yml.md#checks-that-run-a-target)):
`dev test -- <arg>…` is `dev run <target> -- <arg>…`, flags included,
listed in the Lifecycle section under the check's name.

A target with no `run:` is refused by name: nothing executes its stage.
`dev help run` lists only the targets with one, each with where it would
run as `dev help build` does, and completion offers their names.

Placement is `build`'s ([Where a verb runs](#where-a-verb-runs)), with
one more question: can the environment the target is placed in *execute*
its platform? An image executes its own OS's builds alone, and a Linux
image the project cross-builds `win64` in builds the client it cannot run. A
target whose placement does not execute its platform is refused naming
the placement and the channel that ships it to a host that can —
`dev run snappy-steam-win64: no host here can execute win64;
`dev deploy staging` ships it to one that can` — and the listing marks
it `(no win64 host here; …)`. The same question narrows a partial name:
`dev run cellbound-3d-editor` on the Mac is the macos editor when the
linux one is placed where this host cannot execute it. `--runner` and
`--container` skip the question: the host named executes it or not.

## `dev package`

```
dev package [TARGET] [--no-build] [--runner L | --container] [--fetch]
```

`package` implies `build`, make-like. For the selected target:

1. A target whose declaration has `packager: none` is refused by name:
   it is built, never packaged.
2. The target is made as `dev build` makes it — what it demands of the
   lock installed, its `depends_on:` built, then the `builder:` script,
   or the checkout copy for a target without one — unless `--no-build`
   was given or the store's artifact is **current**: packaged from a
   clean tree at the commit the tree is at now, in which case nothing of
   `build` runs. A dirty tree is never current, so an uncommitted change
   rebuilds every time.
3. The packager writes `<target>.<ext>` beside the stage: `archive`
   zips the stage (or writes `.tar.zst`, split into parts with a
   `MANIFEST` when asked); `rubygem` runs `gem build` in the gem's root
   of the stage over `<name>.gemspec` and writes the `.gem`; `as-is` adopts the one file
   the stage holds; a `packager:` script writes whatever it writes at
   `$DEV_ARTIFACT.<ext>`. See [Packagers](dev-yml.md#packagers).
4. Before `archive` writes, every channel whose `targets:` names the
   build is shown the tree as it ships — the `files:` selection, not the
   install — and may refuse it. Most channels take any tree; `gh`
   refuses a [self-contained tree](dependencies.md#self-contained-trees)
   that is incomplete for the install every lock that pins it runs: a
   `dependencies.rb` without its `deps.lock` (or the reverse), a lock
   pinning no Ruby, no `exe/`, or a `bin/<name>` an `exe/<name>`'s
   launcher would overwrite. The refusal names the channel and each gap;
   nothing is written, and a previous artifact stays as it was. A plain
   asset — neither manifest nor lock — is accepted as it is. `as-is` and
   a `packager:` script present no tree: the one adopts a file, the
   other's archive is its own.
5. `build-id.json` is stamped last, so a failure anywhere above leaves no
   manifest and the directory does not read as an artifact:

```json
{
  "stamp": { "schema": 1, "dev_version": "…", "written_at": "20261104T123000Z" },
  "build": "cellbound-3d-win64-release",
  "sha": "0123456789ab", "dirty": false,
  "packaged_at": "20261104T123000Z",
  "builder": "script", "builder_version": null,
  "build_id": "1.4.0+0123456789ab",
  "archive": "cellbound-3d-win64-release.zip", "archive_sha256": "…"
}
```

The **build id** is `<semver>+<sha>` from a clean tree,
`<semver>+<sha>.dirty.<utc instant>` from a dirty one, and
`<semver>+unknown.<utc instant>` outside git. The semver is the first
line of the repo's `VERSION` file when the stamp is written, `0.0.0`
when there is none.

A current artifact is still re-archived and re-stamped; only the compile
is skipped. For the same reason `dev cache gc` keeps the current build's
directory whole, stage included, and reclaims one stamped from another
commit or a dirty tree; see
[the lifecycle store](data-root.md#the-lifecycle-store).

`--fetch` applies to a remote package: the artifact and its manifest are
brought back into this machine's store for the build, where `dev deploy`
here reads them. Without it the artifact stays in the store of the host
that packaged; see [`--fetch`](#--fetch).

A release build is packaged by `dev release <version> <target>`, which
implies `package` the same way and puts the artifact on the GitHub
release from the host that packaged it ([One build](#one-build)).

## `dev deploy <channel>`

```
dev deploy <channel> [--release V] [--allow-stale] [--dry-run] [--runner L]
```

A deploy is the channel, whole. The channel's `targets:` is the shape of
one shipment, decided once in `dev.yml`; the verb takes no target and no
flag narrows the set. A destination that should take fewer targets is a
second channel. `deploy` never builds. It ships what `package` left in
the store, or, with `--release V`, what `release` attached to the GitHub
release, and refuses with the fix named when that is not enough.

### What ships

1. **Shipments.** One archive per target the channel accepts. A
   `targets:` entry on a declaration with several configs names its
   config (`cellbound-3d-win64-dev`, not `cellbound-3d-win64`); the
   platform may stay open, and `cellbound-3d-release` over two
   platforms is two shipments. A declaration with one config or none
   needs no naming.
2. **Source.** From the store: the artifact of each shipment. One
   missing is refused with "`dev package <target>` first". From a
   release: the archive of each shipment. One the release does not carry
   is refused — a release ships what `release:` cut into it; the store
   never substitutes.
3. **Staleness.** A store artifact whose `build-id.json` is not from a
   clean tree at this commit is refused unless `--allow-stale`, which
   ships it and marks it in the report. A release is cut from a tag, so
   `--allow-stale` beside `--release` is refused.
4. **Exports.** Each shipment carries the pins its build exports across
   the release boundary ([One build](#one-build)): a release's archive
   as its `release.json` entry records them, a store artifact as this
   host's lock says now — the artifact was packaged from this checkout.
   A publisher whose destination installs the archive's dependencies
   beside it (ficsit's `.uplugin` `Plugins`) reads them there, the same
   way from either source. Beside the exports, a shipment carries the
   pins of the targets its build `carries:`
   ([Carrying pins for a tool](dev-yml.md#carrying-pins-for-a-tool)),
   read the same two ways; a publisher that installs the archive writes
   them beside the tree. And a shipment carries what its build installs
   at a destination — its target's `deps:` groups, as the entry's `deps`
   or this host's lock — for a publisher whose destination installs
   dependencies by name ([brew](#brew)).

When the project declares a release, every declared channel's targets
are among the release's — checked at load, so `--release V` always finds
what the channel ships.

### Tracks

An artifact from the store ships on the channel's **testing** track; an
archive of a release ships on its **live** track. The source decides, and
nothing in `dev.yml` or on the command line changes it. Each publisher
maps the two tracks onto its destination's own (Steam's beta and default
branches, SMR's `beta` and `release` stabilities, a staging rsync's one
track).

### From a release

With `--release V`, `release.json` is downloaded from the GitHub release
`v<V>` first; a tag with no release is refused naming the `dev release`
that would cut it. The selected archives are downloaded under their asset
names into the store's `.releases/v<V>/` and each is verified against
the SHA-256 `release.json` records (a split set's `MANIFEST` first, then
every part against it). A file already there that verifies is not
fetched again — `release` leaves the archives there as it attaches them —
so a release fanned out over several channels, or deployed from the host
that cut it, crosses the wire at most once. A file that does not verify
is deleted and the deploy refused with nothing shipped. `dev cache gc`
keeps the newest few releases' directories
([Data root](data-root.md#dev-cache-gc)).

### The protocol

The channel's publisher ships the selection in one call. A `run:` script
runs at the repo root once per archive with
[the channel script's environment](dev-yml.md#the-channel-scripts-environment);
a nonzero exit ends the deploy at that archive, named with the code, and
the archives before it shipped. A lock-contributed publisher ships its
own way ([Built-in publishers](#built-in-publishers)).

A script's destination is bare — nothing there resolves what the archive
was built against — so before each run dev places the archive's peers
([`dev run`](#dev-run)) in a stage of the archive's own under the scratch
(`<scratch>/peers/<build>/`), emptied first, laid out as the runtime the
script ships to: a ficsit plugin's exported mods under
`FactoryGame/Mods/<Mod>/`, each the target the archive itself was cooked
for (an Alpakit `LinuxServer` zip gets `SML-server-linux64`). The script
finds the stage as `DEV_PEERS`, set exactly when a peer was placed, and
ships it beside the archive or not as its destination wants. A peer not
in this host's cache, or exported at a version this checkout's lock does
not pin, is refused before the run.

The publisher has the terminal: a script's lines and prompts (`gem
push`'s OTP) land as written. The report:

```
┏━━ Deploying staging (testing track) ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
┃ cellbound-3d-server-linux64-release (1.4.0+3f2a1c9d8e7b): cellbound-3d-server-linux64-release.zip
┃ Shipping via run: ./bin/stage
┃ …the script's output…
┃ ✓ Shipping via run: ./bin/stage
┃ ✓ Recording as GitHub Deployment
┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
✓ staging deployed! 1 archive (testing track), GitHub Deployment #41 → https://github.com/<owner>/<repo>/deployments/staging
  run: ./bin/stage
```

A release's frame reads `(live track, release v1.2.0)`; a stale artifact
shipped under `--allow-stale` says so on its line. `--dry-run` selects
and reports, ships nothing and records nothing; a publisher that reads
its destination adds what it found there and what the deploy would move
([gh](#gh) reports its heads and the candidate), and a refusal under
`--dry-run` records no failed deploy either.

Under a remote dispatch (`--runner`, or a channel `environment:` this
machine is not) the host selects from **its own** store, or downloads
the release into its own store. An artifact is never fetched across the
dispatch for a deploy.

### Every channel at once

```
dev deploy --release V [--dry-run] [--runner L]
```

With no channel, `--release V` fans out: every channel in declaration
order, each run as `dev deploy <channel> --release V` and headed by that
line, then `v1.2.0 shipped to 2 channels: steam, rubygems`. The first
channel that refuses ends the fan-out there; the earlier channels are
deployed and recorded, the error names the channel, and naming the
channels ships the rest. `--allow-stale` qualifies a store
selection and is not accepted here. Bare `dev
deploy` is refused: the store ships one channel at a time.

### The deploy record

Every deploy that ships is recorded as a **GitHub Deployment** on the
project's repo:

| GitHub Deployment | dev writes |
| --- | --- |
| `environment` | the channel's name |
| `ref` | the commit the artifact was packaged from (`build-id.json`'s sha), or the release's tag under `--release`. One deployment per distinct ref among the shipments, so `--allow-stale` shipping two commits records two. An artifact packaged outside git has no ref and cannot be recorded. |
| `payload` | `{ schema: 1, track: testing \| live, builds: [{ name, build_id }] }` |
| `description` | `dev deploy <channel>: <build names>` |
| `production_environment` | `true` on the live track |
| `auto_merge`, `required_contexts` | `false`, `[]` — the record describes a deploy and never gates one |
| one status | `success` with the publisher's **receipt** as its description (cut at GitHub's 140 characters), or `failure` with the protocol's error |

The receipt is the publisher's one-line statement of what it did (`run:
./bin/stage`; `pushed to https://rubygems.org: …`). Some publishers add a
**hint** — what to do now that it landed — which the epilogue prints
after the receipt.

Recording never masks the protocol: a deploy that shipped but could not
be recorded fails *after* the shipping step with `✗ Recording as GitHub
Deployment`, so the upload is never mistaken for undone; a failed deploy
whose failure record the forge refuses says so on stderr beside the
protocol's error. The write goes through `gh api`, so the token `gh`
holds needs `deployments: write` (the `repo` scope has it; a fine-grained
token names it).

## `dev deploy status`

```
dev deploy status [--release V]
```

Reads the records back, per channel in declaration order: the latest
deployment's state, track, ref and time, the receipt, then the builds it
carried.

```
rubygems  – nothing deployed
staging   ✓ testing from 3f2a1c9d8e7b at 2026-11-05 17:02 UTC — run: ./bin/stage
          cellbound-3d-server-linux64-release (1.4.0+3f2a1c9d8e7b)
steam     ✗ testing from 9b8c7d6e5f4a at 2026-11-04 09:10 UTC — failed: deploy script `./bin/steam` for cellbound-3d-win64-release → steam exited 2
```

A deployment the forge holds without a status reads `… pending …`.
`--release 1.2.0` asks of the tag `v1.2.0` only, so the output is the
checklist of which channels carry that release and which still read `–
v1.2.0 not deployed`.

Status is the channel's, not the release's: the release records what the
cut made, the deployments what each channel received. That is why the
command lives under `deploy`, and why no channel may be named `status`.

## `dev release`

```
dev release [<version> | major | minor | patch] [--yes]
dev release <version> <target> [--runner L | --container]
```

Cuts a release and stops: the tag and the archives on the GitHub
release, nothing deployed. Distribution is `dev deploy <channel>
--release <version>`, a week later from the same bytes if need be.

The one-word form is the cut: this checkout's git, the GitHub release,
and one run of the two-word form per release target. The two-word form
is that unit on its own — one build, packaged at the tag where its
placement runs it and put on the release from there ([One
build](#one-build)).

The version is the word given, or the next of the one in `VERSION`: no
word bumps the patch, `minor` and `major` the part named. A project
without a `VERSION` file, or with one that is not three numbers, is
released by the version given only.

### The plan

The verb reads the checkout and moves nothing: it never fetches or pulls,
so the release is cut from this checkout as it stands. The tree must be
clean and HEAD on a branch (any branch: a `1.x` kept for patches releases
as `main` does). A tag `v<version>` elsewhere than HEAD is a version
already cut and is refused; one already **on** HEAD means a previous run's
cut landed, and this run resumes at the push. A bare `dev release` (or a
bump word) reads the same fact before it bumps: when `VERSION`'s own tag
is on HEAD, the version to release is that one, not its next — the retry
after a failed build resumes the cut it belongs to. An explicit version
always cuts that version.

```
┏━━ Release: 1.1.0 → 1.2.0 ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
┃ Base: main @ 437d12253339 — 3 commits since v1.1.0 (2 ahead of origin/main, unpushed)
┃ Notes:
┃   437d122 Fix the server's shutdown
┃   …
┃ Steps:
┃   1. Bump VERSION 1.1.0 → 1.2.0
┃   2. Tag v1.2.0
┃   3. Push main + tag v1.2.0 to origin
┃   4. Create GitHub release v1.2.0 as a draft
┃   5. Release cellbound-3d-linux64-release, cellbound-3d-server-linux64 at the tag, each from the host that packages it
┃   6. Publish GitHub release v1.2.0 with release.json
┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
? Proceed? (y/N)
```

The base line says which checkout is being released and how far it is
from `origin/<branch>` as last fetched (`never fetched` when the remote
branch is unknown). That drift is a warning to weigh, not a refusal. The
notes are the one-line log since the previous tag, merge commits left
out and a merged branch's commits kept together, or `Release v1.2.0.`
for a first release.

`--yes` skips the confirmation. At a terminal, `n` aborts with nothing
cut. With no terminal to ask at and no `--yes`, the verb refuses: a
release is never cut on an assumed yes.

### The cut

1. When the project keeps a `VERSION` file at another version, it is
   written and committed as `Bump version to 1.2.0`, together with the
   `Gemfile.lock` lines that mirror it when the project is a gem whose
   gemspec reads `VERSION`. HEAD is tagged `v1.2.0`. Resuming skips this.
2. The branch and the tag are pushed to `origin`.
3. The GitHub release is created once, as a draft (`gh release create
   --verify-tag --draft`, notes from the plan). A release the forge
   already holds for the tag — a draft a failed run left, or one
   published — is used as it is.
4. Each release build, in declaration order, is released **at the tag**
   by running `dev release <version> <target>` as itself ([One
   build](#one-build)), so each dispatches by its target's
   `environment:` and the builder has the terminal — on this machine, in
   the container, or on a runner. Nothing crosses back from a remote
   host but the build's fact on the forge: this machine's store is no
   waypoint, and a build placed on another host, or runner-only, is
   released from here all the same. The bump commit makes every earlier
   artifact stale, which is why the cut comes first and why the build ids
   read `1.2.0+<tag sha>`.
5. Each release build's fact is read back from the draft and checked:
   it is on, its asset is among the release's, and its build id was
   stamped from a clean tree at the tag's commit; one released from
   another tree is refused. `release.json` — the tag, its commit, the
   archives in release order — is composed from the facts and uploaded,
   and the draft is published last (`gh release edit
   --draft=false`): a repository with immutable releases freezes the
   asset list the moment a release is published, so nothing publishes
   before the assets are on. A project with a channel whose publisher
   owns the forge's latest designation (the [gh channel](#gh)) publishes
   with `--latest=false`, and the plan's step says so: the designation is
   that channel's head, moved by `deploy`, never by a cut.

```
✓ v1.2.0 released! (0123456789ab, from main) → https://github.com/d3mlabs/cellbound-3d/releases/tag/v1.2.0
  cellbound-3d-win64-release-1.2.0.zip (1.2.0+0123456789ab)
  cellbound-3d-server-linux64-release-1.2.0.zip (1.2.0+0123456789ab)
Nothing deployed — ship it: dev deploy <channel> --release 1.2.0
```

The release is cut whether or not the repository freezes its releases,
and the verb reads the created release back: one the forge reports
mutable (`immutable: false`) is warned about before the deploy hint,
naming the repository setting (Settings → General → Releases → Immutable
releases) — its tag and assets can still change, so no head may point at
it, and `deploy gh` refuses it. Enabling the setting freezes the releases
cut from then on; one already cut stays mutable.

A run that fails after the tag is pushed leaves the release uncreated or
a draft; running it again finishes it: the run resumes at the push,
creates the draft if missing, reads each build's fact from the release
before dispatching anything, runs the unit of each build not yet on,
and publishes. The cut keeps no record of its own between runs; the
release is the record. A build whose fact is on, its asset among the
release's and its build id from a clean tree at the tag's commit, is
done whoever put it there: the cut notes it as `already on` and does not
send its unit anywhere — so a build released by hand from another host
(below) is not sent back to the host that failed. A release found
already published with every build on and `release.json` among its
assets is finished: the run reads the manifest back, says `is already
released`, and writes nothing. A release found already published with
a build or the manifest missing takes the assets only where the
repository still allows it: on one with immutable releases the list
froze at publish, and the run fails naming the one remedy — release
the next version.

Publishing commits the release. Nothing dev offers revises one after
that — not a rebuilt asset, not a unit run again; a release found wrong
once published is superseded by the next version, which is the forge's
rule under immutable releases and dev's rule everywhere.

### One build

```
dev release <version> <target> [--runner L | --container]
```

The unit the cut runs per release target, and the repair step inside an
unfinished cut: when one build's unit failed and its host is not coming
back soon, the operator releases that build from a host the placement
would not pick — `--runner <label>` to another pool, or natively on a
machine that can build it — and then runs `dev release <version>`
again, which finds the build on and finishes the cut. The unit never
creates the release and never publishes it: the draft is the cut's to
create, from the pushed tag, and publishing is the cut's last step,
after every build's fact is checked. It dispatches by the build's
placement exactly as `package` does — the flags are `package`'s
dispatch flags — and on that host:

1. Before anything is built, the host refuses a build `release.targets`
   does not name, a dirty tree, a `VERSION` (when the project keeps one)
   that does not read `<version>`, and a `v<version>` with no release on
   the forge — the cut creates it, and a unit never does, since the
   release needs the pushed tag and the identity that made it. Each
   refusal names the fact.
2. `dev package <target>` runs as itself: the build is skipped when the
   artifact is current, the stage archived, the artifact stamped into
   that host's store.
3. The build's fact on the release is read — `<target>-<version>.release.json`,
   one file per build, so hosts releasing in parallel never write the
   same one. A fact naming this build id whose asset is on means the
   work is done: the unit prints `already on v<version>` and uploads
   nothing. The build id, not the archive's digest, is the identity: a
   current artifact is re-archived, and an archive of the same clean
   tree at the same commit is the same release build by the rule that
   skipped its compile.
4. Otherwise the archive is gathered under its release name in that
   host's store, `.releases/v<version>/` — `<target>-<version>.<ext>`
   (`cellbound-3d-win64-release-1.2.0.zip`; a split set's parts as
   `<target>-<version>.tar.zst.00`, … with a rewritten
   `<target>-<version>.MANIFEST`), each a hard link to the slot's file,
   so the release costs no bytes and the gathered bytes outlive the
   slot's next packaging — which is where `deploy --release` on that
   host looks before downloading. The assets are uploaded with
   `--clobber`, then the fact is written beside them and uploaded: a
   fact on the release means its assets are.

Under `--runner` the two words ride to the runner as the verb, and the
job's own token is what uploads: the shipped workflow grants it
`contents: write` and sets it as `GH_TOKEN` on the verbs step ([Where a
verb runs](#where-a-verb-runs)). `--fetch` does not apply: a release is
not a reason to bring an artifact here.

`release.json` is what `deploy --release` reads, and what a project
consuming this release through a `gh` row reads for the pins it
inherits; the cut composes it from the facts before publishing.

```json
{
  "stamp": { "schema": 1, "dev_version": "…", "written_at": "20261106T123000Z" },
  "tag": "v1.2.0", "sha": "0123456789abcdef…",
  "archives": [
    { "build": "cellbound-3d-win64-release", "name": "cellbound-3d-win64-release-1.2.0.zip",
      "sha256": "…", "build_id": "1.2.0+0123456789ab",
      "exports": [
        { "integration": "gh", "name": "ai-flow", "coordinate": { "repo": "d3mlabs/ai-flow" },
          "version": "v1.1.2", "targets": [],
          "source": "0b19a372029d4df04fe663b61bc436fc0178c43a",
          "metadata": { "repo": "d3mlabs/ai-flow", "commit": "0b19a372029d4df04fe663b61bc436fc0178c43a" } },
        { "integration": "ficsit", "name": "SML", "version": "3.11.1",
          "targets": ["SML-win64", "SML-server-linux64"],
          "metadata": { "targets": { "SML-win64": { "hash": "SHA256=…" }, "SML-server-linux64": { "hash": "SHA256=…" } } } }
      ] }
  ]
}
```

Each archive's `exports` are the pins its build exports across the
release boundary: the lock's pins in the groups the build's target
`exports:` and in those of every target it `depends_on:` ([Edges
between targets](dev-yml.md#edges-between-targets)) — the artifact
carries what the targets it was built on export, as a dependent in the
same project inherits them along the edge. Its `deps:` stay out:
nothing of the target is built on the consuming side. Each pin is
recorded at the address the upstream read it from (`integration`,
`name`, and the `coordinate` for channels that have one — a tap, a
repo, a git remote, a url, an image floor, a Steam app and branch, keyed
by kind), at the version locked (a cask records none — Homebrew names
no version for one, and the name is the whole coordinate), with the
targets its pin locks in dev's grammar (empty for a universal artifact),
and carrying the pin itself:
its `source`, its `hash` where it has one, and its `metadata` — the
integration's facts, less the placement and provenance the consumer's
own walk restates. The interpreters never export
(a library does not pick its consumer's Ruby — [Groups](dependencies.md#groups)),
nor do the gems and pip pins that install under one, nor an image. The
pins are read from the releasing host's lock after the build, by
`release <version> <target>`, and written into its fact; two builds of
one lock export the same pins.

A consumer's `gh` row naming this release admits the exported pins into
its own closure, each at its address and exact version, minted from the
carried pin without asking its channel — a formula the tap has since
moved past still locks at the version the upstream built against
([Dependencies: gh](dependencies.md#gh)); a cask, by name, against its
own universe. A `release.json` written
before exports carried the pin is still read; its pins resolve against
their channels as before.

Beside `exports`, an archive's entry records two more lists when they
are not empty. `carries`, by group: the pins of the targets the build
`carries:`, whole ([Carrying pins for a tool](dev-yml.md#carrying-pins-for-a-tool)).
`deps`: what the build **installs at a destination** — the lock's pins
in the groups its target consumes (`deps:`), each whole, placement
kept, so a publisher that installs the archive somewhere (brew's
`depends_on` and `resource` regions, [brew](#brew)) renders from what
the release said and not from the deploying host's lock. Images and
versionless pins stay out of `deps`; a `gh` consumer reads only
`exports`.

## Channels

A project's channels are the ones it declares under `commands: deploy:`
([Deploy channels](dev-yml.md#deploy-channels)). The lock supplies the
publishers a declaration without `run:` binds to: every integration
with a publisher contributes one of its own name to a project whose lock
pins it, and [gh](#gh) — the project's own releases, a destination every
releasing project has and none pins — is contributed by the declaration
itself. A publisher the lock contributes that no declaration names is no
channel: the lock says what a project *could* ship through, only
`deploy:` says what it ships. Each declaration binds by name:

| Declared | Contributed | Result |
| --- | --- | --- |
| with `run:` | any | the script is the protocol; dev still selects, checks and records |
| without `run:` | a publisher of that name | the declaration configures it: `targets:` is the accept set, `desc` the row, the protocol the integration's |
| without `run:` | none | bound with a fault saying which fix applies: *this dev ships no `x` publisher* (`dev up` once a release ships it) or *deps.lock pins no `x`* (depend on it, `dev deps update`), or declare `run:`. The channel lists in `dev help deploy` with the cause on its Protocol line and `deploy <channel>` refuses with it; every other verb runs. |
| without `run:` | a publisher taking another kind of artifact than an accepted target packages | bound with a fault the same way (*rspock packages an archive, rubygems takes gem*); the refusal names the packager to declare. Checked when the project loads, for the packagers whose output is known then: `archive`, `rubygem`, an `as-is` with `kind:`. A script's output, and a bare `as-is`'s, is checked by the publisher when it ships. |
| — | a publisher | no channel. `dev help deploy` ends with the offer — *Also available from dependencies.rb, not declared under `deploy:` in dev.yml: brew* — and `dev deploy brew` refuses with the declaration it would take. |

`dev help deploy` lists each channel with its environment, its accept set
expanded to builds (`Accepts: …`), where its protocol comes from
(`Protocol: run: ./bin/stage`, `Protocol: publisher: steam`) and how its
destination keeps its head (`Head: pointed`, `Head: derived`); a channel
bound with a fault has no publisher to ask and shows no head line.

## The channel contract

Two rules hold for every publisher, script or built-in, and make the verb
the same over either:

- **A publisher reads the archive and never rewrites it.** The file is
  what `build-id.json` or `release.json` says it is, before and after a
  deploy. A channel that needs another layout unpacks or stages into its
  **scratch**, `<data root>/artifacts/<project>/.<channel>/`, created
  before the publisher runs and kept between deploys (an unpacked tree
  Steam's content builder diffs against, SMR's staged upload).
- **A publisher ships what the verb selected and never selects on its
  own.** The accept set, the config choice, the source, the staleness and
  force rules are the verb's and identical for every protocol.

Credentials come from `dev cred` or the script's environment, never from
`dev.yml`.

**Head.** Every channel has a head — what the channel answers when
asked for a series and nothing finer — and one rule holds across channels:
`release` never moves a head, `deploy` moves exactly one. The mechanism
is the destination's, and every publisher declares which of two it has:

- **pointed** — the store keeps a movable pointer (a registry tag, a
  formula's stable `url`/`sha256`, a Steam branch's live build, an EGS
  label, what a `run:` script's destination holds after the last run).
  `deploy` moves it to the shipped version; deploying an earlier release
  again moves it back, so the head may sit below the greatest version the
  store carries.
- **derived** — the store keeps versions and no pointer (rubygems.org,
  SMR). dev computes the head by one rule: the greatest non-prerelease
  version there. `deploy` moves the head by publishing a greater version,
  and nothing moves it back.

A head is kept per **series** — every version of one major, `v1`, `v2`:
a pointed channel holds one pointer per series it serves, a derived
channel's head within a series is that major's greatest release. A
deploy never crosses a major: `v2` moves and `v1` stays.

A head has two readers, and no host is one. A **workflow caller**
names the series in its `uses:` (`d3mlabs/ai-flow/.github/
workflows/ai-commands.yml@v1`) and takes whatever `v1` points at on each
run. A **project's lock** writes a range (`gh "d3mlabs/ai-flow", "^1"`
in its `dependencies.rb`) and resolves it, on a pointed channel, among
the **deployed** releases: a release at or before its series' head, of
a series that has one. `^1`, `>=1`, `^1.2` and `>=1.2 <2` all read
the pointer; `dev deps update` locks what `v1` points at, the version
and the commit, from the same pointer the caller's `@v1` resolves. A
rollback is `dev deploy gh --release <previous>`, which moves `v1`, and
the next re-lock follows it down whatever the range's spelling; nothing
re-locks the greatest tag the operator just rolled away from — a
rollback, which is a `deploy`, reaches the caller and the lock alike. A
release cut and not deployed is reachable by `tag:` or `sha:` alone,
which are exact and never gated. A channel that keeps no pointer, and
every derived channel, resolves to the greatest satisfying version. The
lock report says which rule chose — `series head v1 → v1.3.0`, or
`greatest satisfying` below the heads — and what the heads passed over
([dependencies.md](dependencies.md#series-heads)). A runner host follows
nothing: its jobs run the checkout they are given, and the tool that
checkout pins is installed from its lock by the job's own `dev up`
([Runners: what a slot runs](runners.md#what-a-slot-runs)).

The head is not the greatest version there. A range wants what is
deployed; after a rollback the deployed version is lower than the
greatest one cut, and the resolver's answer follows the head, not the
tag list. The set of strategies is closed: a destination that keeps no
pointer and whose versions are not totally ordered is a third strategy to
name in dev before it gets a publisher, never a special case inside one.

**Acceptance.** Whether a tree is complete for a destination is the
destination's to say, and it says so at `package`, not on the host
installing it: every publisher is shown the tree as it ships before the
archive is written, and the default accepts any. A destination that
installs a tree by rules of its own refuses an incomplete one there,
naming the gap — `gh` and the self-contained tree, whose gaps the
install would otherwise find on an agent host after the release is
immutable. The verb asks every publisher the same way and knows no
channel by name; a channel that does not name the build is not asked.

**Options.** What a publisher cannot know from a build — the
destination's identifiers — the channel declares under its own name
(`steam:` on the `steam` channel). The publisher reads them first thing
in a deploy and refuses a missing or malformed key by name before any
archive is unpacked or tool run. Options are refused beside `run:`: the
script replaced the publisher they would configure.

**Unpacking.** A destination that takes a directory gets the archive
extracted into the scratch in every form `package` writes (zip,
`.tar.zst`, a split set through its `MANIFEST`). The extracted directory
is replaced on each deploy so nothing from a previous one rides along.

### Built-in publishers

| Channel | Contributed by | `testing` | `live` | Head | Credentials |
| --- | --- | --- | --- | --- | --- |
| `rubygems` | a `gem` declaration | refused: rubygems.org has no track that is not live | `gem push` of each `.gem` | derived: the greatest non-prerelease version pushed | `dev cred` `rubygems/api_key` (`GEM_HOST_API_KEY` overrides; the shipped publish workflow sets it from a trusted-publishing token) |
| `ghcr` | an `image` block | pushed as `ghcr.io/<org>/<name>:testing-<build id>` | pushed as `ghcr.io/<org>/<name>:<version>` | pointed: a tag at a digest (dev moves none yet) | the registry login's: gh's token with `write:packages`, or `DEV_REGISTRY_TOKEN` |
| `steam` | a `steam` app pin | set live on the `beta` branch | uploaded; the operator sets it live on `default` in Steamworks | pointed: the branch's live build | `dev cred` `steam/username`, `steam/password` (or steamcmd's cached login) |
| `egs` | the `egs` BuildPatchTool pin | labelled `Testing` | labelled `Live` | pointed: the label | `dev cred` `egs/client_id`, `egs/client_secret` |
| `ficsit` | a `ficsit` mod pin | SMR stability `beta` | SMR stability `release` | derived: the greatest `SemVersion` at `release` stability | `dev cred` `ficsit/api_key` (`FICSIT_API_KEY`) |
| `brew` | a formula pinned from a tap | refused: a formula points at a release asset | the tap's formulae rewritten to the release's assets | pointed: the formula's stable spec | the `gh` login, pushing to the tap |
| `gh` | declaring a `gh` channel | refused: a head points at a release | the release's series tag `v<major>` moved to its commit; GitHub's latest designation when its series is the newest deployed | pointed: the series tags and the latest designation | the `gh` login, writing the repo's refs and releases |
| `runners` | declaring a `runners` channel in a fleet repo | refused: each host downloads the plan from a release | the plan's runner groups converged at the org; one `dev-fleet.yml` run dispatched per joined host, each running `dev runner apply` there ([The fleet](runners.md#deploying-the-fleet)) | pointed: each host's generation, moved by every apply | the `gh` login with `admin:org` for the groups; the fleet repo's own token in the job |

A `run:` channel's head is pointed: the script's destination holds what
the last deploy left there, and dev reads nothing back from it.

Each publisher takes one kind of artifact — `rubygems` a `.gem`, `ghcr`
an image, `steam`, `egs`, `ficsit` and `brew` an archive; `gh` and
`runners` take any file. A declared channel over a target whose packager produces another
kind is bound with a fault when the project loads
([Channels](#channels)); a publisher also refuses a file of the wrong
kind before shipping anything, which is the only check a `packager:`
script's output gets.

#### rubygems

Runs `gem push --host https://rubygems.org <archive>` once per `.gem` at
the repo root, the API key handed through the environment. An archive
that is not a `.gem` is refused before the first push. A store artifact
is refused: a pushed version can never be reused, so a working artifact
has nowhere to go; the message names `dev deploy rubygems --release <v>`.
Receipt: `pushed to https://rubygems.org: <file>, …`.

The project publishes from the workflow dev ships. Copy
`share/workflows/dev-publish-rubygems.yml` verbatim to
`.github/workflows/dev-publish-rubygems.yml` and commit it; a `deploy
rubygems` from a project without it is refused and names the `cp`. The
workflow runs on `ubuntu-latest` when a release is published, or by hand
with a `version` input for a release that already carries its assets. It
converges the runner with `d3mlabs/dev/up`, waits for `release.json` on
the release (a guard from before `dev release` published last; the
assets are on when the event fires), exchanges the job's OIDC token for a push key that lives for the
job under rubygems.org trusted publishing, and runs `dev deploy rubygems
--release <v>`. No API key is stored anywhere.

On rubygems.org, once: register a trusted publisher for the gem — a
pending one for a gem not yet pushed — with this repository and the
workflow file `dev-publish-rubygems.yml`. A first push must name the
account that owns the new gem: set the repository or organization
variable `RUBYGEMS_OWNER` to that account's rubygems.org handle or id.

#### ghcr

Each archive is a `docker save` tarball of one image tagged
`ghcr.io/<org>/<name>:<anything>`; the archive decides the repository,
the track decides the tag. Every archive is `docker load`ed first — a
tarball that is not an image, carries no tag, or is tagged under another
registry refuses the deploy with nothing pushed — then each image is
tagged and pushed inside one registry login. The testing tag spells the
build id's `+` as `-`. Receipt: `pushed <ref>, …`.

#### steam

```yaml
steam:
  desc: Steam depots
  targets: [cellbound-3d-steamworks-win64-release, cellbound-3d-server-linux64-release]
  steam:
    app: 480                                   # the AppID
    depots:                                    # one DepotID per build pattern
      cellbound-3d-steamworks-win64: 481
      cellbound-3d-server-linux64: 482
    branches: { testing: beta, live: default } # optional; these are the defaults
```

Each accepted build must match exactly one `depots:` pattern. A deploy
unpacks each archive into `.steam/depots/<DepotID>/`, writes the content
builder's scripts under `.steam/scripts/` and runs `steamcmd +runscript`
on a `0600` script (login, `run_app_build`, quit), so credentials are on
no command line. `.steam/output/` keeps steamcmd's chunk cache, which the
next upload's delta is computed against.

The testing track sets the build live on the testing branch. Steam
refuses to set the `default` branch live from a script, so the live track
uploads the build and the receipt names the Steamworks page where to set
it live; `branches: { live: <beta branch> }` sets that branch live
instead. Receipt: `steam build <BuildID> of app <app> (depots …) set live
on <branch>`, or `… uploaded — set it live on the default branch in
Steamworks: <url>`.

The build account is `dev cred` `steam/username` (`STEAM_USERNAME`); its
password `steam/password` (`STEAM_PASSWORD`), or steamcmd's cached login
for that account when absent (a CI runner logs in once interactively,
Steam Guard included).

A `steam` **depot pin** (the read side — a dedicated server a project
runs its mod in) is also a runtime: `dev run` places a target's peers
into its install, for the platform the pin's one target names
([`dev run`](#dev-run)).

#### egs

Epic's only publishing tool is BuildPatchTool, so pinning it
(`egs "BuildPatchTool"` in `dependencies.rb`) is what contributes the
channel.

```yaml
egs:
  targets: [cellbound-3d-win64-release]
  egs:
    organization: o-abc123                   # the Organization ID
    product: p-def456                        # the Product ID
    artifacts:                               # one Artifact per build pattern
      cellbound-3d-win64:
        id: a-789xyz                         # the Artifact ID
        launch: Cellbound3D.exe              # relative to the build root
        args: ""                             # optional
    labels: { testing: Testing, live: Live } # optional; these are the defaults
```

Each accepted build must match exactly one `artifacts:` pattern and be
win64 or macos; a linux64 build is refused before anything runs. Per
shipment the archive is unpacked into `.egs/builds/<target>/`,
`BuildPatchTool -mode=UploadBinary` runs with the build root,
`BuildVersion` the build id and a `CloudDir` of `.egs/cloud/<artifact
id>/` (kept, so the tool diffs against the previous upload), then
`-mode=LabelBinary` applies the track's label. A working artifact is
labelled `Testing` rather than left unlabelled because Epic deletes
unlabelled binaries after a week. Receipt: `egs <version> → artifact
<id>, … labelled <label>`.

The product's client is `dev cred` `egs/client_id` (`EGS_CLIENT_ID`) and
`egs/client_secret` (`EGS_CLIENT_SECRET`); the secret reaches the tool
through an environment variable, never argv. A lock pinning no `egs`
dependency, or a pinned tool not yet installed (`dev up`), is refused.

#### ficsit

The Satisfactory Mod Repository (SMR, ficsit.app). Each shipment is an
Alpakit per-target zip — the mod's `<ModRef>.uplugin` at the root and
cooked content under `Content/Paks/<target>/` — which is what a mod
target's `packager: as-is` leaves in the store. The publisher reads the
mod reference from the `.uplugin` and the target (`Windows`,
`WindowsServer`, `LinuxServer`) from the paks directory; nothing in
`dev.yml` names the mod.

The per-target zips are merged into SMR's multi-target zip, every entry
under its target's directory, under `.ficsit/merge/`. Two builds of one
target (a Steam and an Epic client) are unioned; a file both carry must
be byte-identical, else the deploy is refused naming the file and both
archives. The archives must be one mod's with a byte-identical
`.uplugin`, and the result under SMR's 1 GB.

The mod's **dependencies** are derived, not hand-written. The `.uplugin`
under each target in the merged zip declares, as a `Plugins` reference
with a `SemVersion`, every ficsit mod the shipments export ([What
ships](#what-ships)): the pins of the `ficsit` integration in the groups
the build's target `exports:` — the peers the mod was compiled against
and the mod manager installs beside it. The range is the caret over the
version the lock holds (`SML` locked at 3.11.1 is `"SemVersion":
"^3.11.1"`, SML's own convention), since that is the version the plugin
was built against. A reference the project already writes for the mod —
`{"Name": "SML", "Enabled": true}`, which the engine needs to load the
plugin — takes the range and keeps its other keys; a mod the project
does not reference is added enabled; references to anything else (an
engine plugin) and every other key are left as written. Pins of other
integrations (the SML source tree a `gh` row pins for the build) are no
peer: the mod manager resolves a `Plugins` reference against SMR and
installs only ficsit mods. A build exporting no ficsit pin leaves
the descriptor as the archive had it.

That is the **declared** form of a peer, for a destination with an
installer: SMR stores the mod and its references, the mod manager
installs what they name. The **placed** form is for a bare destination —
the dedicated server `dev run` launches, the stage a `run:` channel's
script ships from — where dev itself puts each exported mod's zip, the
target the destination takes, under `FactoryGame/Mods/<ModReference>/`
([`dev run`](#dev-run), [The protocol](#the-protocol)). The two read the
same exports; nothing in `dev.yml` names a peer in either. The archives themselves are never
touched — the edit is to the laid-out copies, the same under every
target, so SMR still reads one descriptor. Two shipments exporting one
mod at two versions are refused before anything is merged: they were not
packaged under one lock.

The upload is SMR's chunked GraphQL upload in 10 MB parts, finalized with
the track's stability and a changelog naming the builds, then polled
every 10 s for up to 10 minutes while SMR processes it. SMR's own
refusals (a mod not yet approved, a missing disclosure, a `SemVersion`
the mod already has) come back in SMR's words. The version is the
`.uplugin`'s `SemVersion`: deploying a working build twice without
bumping it is refused by SMR on the second upload.

The credential is the user's API key from ficsit.app's settings page:
`dev cred get ficsit api_key`, or `FICSIT_API_KEY`. Receipt: `ficsit:
<ModRef> (<targets>)[, requiring <mod> <range>, …] → <stability>,
version <version> (<id>), auto-approved` or `awaiting approval`.

#### brew

A project whose lock pins anything from a tap through brew gets a `deploy
brew` channel. It ships releases only: a formula points at a release
asset, so a store artifact is refused and `dev deploy brew --release
<version>` is the only form. The formula moves both ways: deploying an
earlier release again is the rollback, and a host whose linked keg is
then past the formula follows on its next converge (`dev up`'s
self-update, the `d3mlabs/dev/up` action) by reinstalling at the tap's
version — `brew upgrade` alone never goes down.

One formula per shipment, named as the build: `Formula/<target>.rb`. The
publisher rewrites the formula's stable `url`/`sha256` pair — never a
`resource`'s or a bottle's — with the asset's download URL as GitHub
reports it and the digest `release.json` carries.

A formula also gets its **regions** rendered, each where it carries the
region's markers on lines of their own: an opening marker and the
`# dev:end` after it. What lies between is rewritten on every deploy that
moves the formula; what is outside (a `caveats`, a `test`, a
`uses_from_macos`, a comment) is the author's and is left byte for byte.
A formula without a region's markers keeps that part as written.

| Region | Markers | Rendered from | Content |
|---|---|---|---|
| deps | `# dev:deps` … `# dev:end`, in the class body | the release entry's `deps` — what the build installs at a destination, the lock's pins in the groups its target consumes (`deps:`), placement kept | `depends_on "<tap>/<name>@<suffix>"` for each brew, ruby or python pin: the tap dropped for homebrew/core, the suffix the lock's `version_suffix`; a pin held everywhere or on both hosts is an unconditional edge, one held on one host is inside `on_macos do` / `on_linux do`, one held in images alone is no edge — a formula installs on a host |
| resources | `# dev:resources` … `# dev:end`, in the class body | the same `deps` | one `resource "<gem>" do url "https://rubygems.org/downloads/<gem>-<version>.gem" sha256 "<hex>" end` per bundler pin, the checksum the lock's; a gem the lock holds without one is refused naming `dev deps update` |
| install | `# dev:install` … `# dev:end`, inside `def install` | the archive, unpacked in the scratch | the tree whole into `libexec/<target>` (the archive is already the target's `files:` selection); when the build pins a Ruby, `libexec/<target>/ruby` — a symlink to that keg's `ruby`, which the tree's `bin/dev` shim execs so the installed tool runs on the Ruby its lock pinned and nothing else on the host's PATH; the carried pins' sidecar `carried-exports.json` at the tree's root when the shipment carries any ([Carrying pins for a tool](dev-yml.md#carrying-pins-for-a-tool)); `GEM_HOME`/`GEM_PATH` into libexec and a `gem install` of each resource's cached download when the build installs gems — the pinned keg's `gem`, so an extension links the Ruby the pointer runs; one `bin.install_symlink` per executable in the archive's `bin/`, the executables contract |

The deps and resources regions read the **release entry**, not the
deploying host's lock: the formula says what the release said, and a
release deployed again renders the same. Other integrations' pins (gh,
image, …) are not brew's to install and render nothing.

```ruby
class DevCore < Formula
  desc "Find repo with dev.yml and run declared commands"
  url "https://github.com/d3mlabs/dev/releases/download/v0.9.32/dev-core-0.9.32.zip"
  sha256 "baa4…"

  # dev:deps
  # rendered by `dev deploy brew` from the dev-core release entry — hand edits are overwritten
  depends_on "d3mlabs/d3mlabs/ruby@4.0.6"
  depends_on "gh"
  depends_on "git"
  depends_on "shadowenv"

  on_macos do
    depends_on "colima"
    depends_on "docker"
    depends_on "docker-buildx"
  end

  on_linux do
    depends_on "unzip"
    depends_on "zip"
  end
  # dev:end

  # dev:resources
  # rendered by `dev deploy brew` from the dev-core release entry — hand edits are overwritten
  resource "cli-ui" do
    url "https://rubygems.org/downloads/cli-ui-2.7.0.gem"
    sha256 "e361…"
  end

  resource "sorbet-runtime" do
    url "https://rubygems.org/downloads/sorbet-runtime-0.6.13749.gem"
    sha256 "0a40…"
  end
  # dev:end

  def install
    # dev:install
    # rendered by `dev deploy brew` from the dev-core archive — hand edits are overwritten
    (libexec/"dev-core").install Dir["*"]
    (libexec/"dev-core/ruby").make_symlink formula_opt_bin("d3mlabs/d3mlabs/ruby@4.0.6")/"ruby"
    (libexec/"dev-core/carried-exports.json").write <<~'JSON'
      {
        "xcode": [ … ]
      }
    JSON
    ENV["GEM_HOME"] = libexec
    ENV["GEM_PATH"] = libexec
    resources.each { |r| system formula_opt_bin("d3mlabs/d3mlabs/ruby@4.0.6")/"gem", "install", r.cached_download, "--no-document", "--ignore-dependencies", "--install-dir", libexec }
    bin.install_symlink libexec/"dev-core/bin/dev"
    # dev:end
  end

  def caveats                          # the author's, outside any region
    …
  end
end
```

The installed tool runs on the pinned keg and nothing else: `bin/dev`
finds the `ruby` pointer beside its tree and execs it, the vendored gems
were built by that keg's `gem`, and the formula's `test do` probes
`dev version --ruby` against the `ruby@X.Y.Z` it depends on.

So a release that adds a file to a target, or a dependency to its
runtime group, needs no tap edit. A build the tap has **no formula for**
gets one authored whole: the class named as brew names it (`dev-core` →
`DevCore`), `desc` from the target's, `homepage` as the release's
repository, the stable spec, and the three regions with their markers —
thereafter the author's to edit outside them. A formula already at that
pair with every region current is left alone; when none moved, the
receipt says `<tap> already points at <tag>: <names>` and nothing is
committed. Otherwise one commit, `<names>: <version>`, is pushed to the
tap's default branch, and the receipt is `<tap>@<sha>: <names> → <tag>`
with the hint `To update locally: brew update && brew upgrade …`.

The tap is the channel's. Name it under the channel in `dev.yml`:

```yaml
deploy:
  commands:
    brew:
      desc: The d3mlabs tap
      brew:
        tap: d3mlabs/d3mlabs
```

Absent, it is the one tap the lock's brew-family pins come from — two
taps in the lock with no `tap:` is refused naming the option, since
where a project pins from (its Ruby, a tool) and where it publishes to
are two facts. The tap is cloned into the scratch
(`.brew/<user>/homebrew-<repo>`) and reset to the remote's default branch
on every run; an archive whose formula opts in is unpacked beside it
(`.brew/archives/<archive>`) to be read.

#### gh

A project that declares a `gh` channel under `commands: deploy:` gets
dev's gh publisher, no pin needed: the destination is the project's own
repository on the forge, where `dev release` already put the bytes. The
channel moves the repo's **heads** and nothing else: no notes, no assets,
no version tag.

```yaml
commands:
  deploy:
    commands:
      gh:
        desc: Series tags
        targets: [dev]
```

The heads are one **series tag** per deployed series — `v1`, `v2`: the
major, as `gh "owner/repo", "^1"` in an adopter's `dependencies.rb`
or `@v1` in a workflow resolves to it; both read the tag, so a deploy
reaches the adopter's lock on its next `dev deps update` and its
workflow on its next job — and GitHub's **latest designation**. `dev
deploy gh --release 1.3.0`
moves `v1` to 1.3.0's commit (created on the series' first deploy,
force-moved after, forward or back: deploying 1.2.0 again is the
rollback), and makes 1.3.0 the repo's latest release when `v1` is the
newest series with a tag, its own included. A 1.x patch deployed after
2.0 is live moves `v1` and leaves latest on 2.0; a pre-release moves its
series tag and is never designated latest. A release the heads are
already at writes nothing. Receipt: `v1 → v1.3.0 (0123456789ab), from
v1.2.0 (fedcba987654); latest → v1.3.0`, with the hint `v1 (^1, @v1)
resolves to v1.3.0 from here` when anything moved.

Releases only: a head points at a release, so a store artifact is
refused and `--release <version>` is the only form. Immutable releases
only: the head is what every lock on the series installs and every
`@v1` workflow runs, so the release it names
must be one the forge has frozen — the repository's immutable-releases
setting, read back from the release as `immutable: true`. A mutable
release is refused before anything moves, naming the setting; `dev
release` warns at the cut when a release comes out mutable.

`--dry-run` reads the forge and reports the heads as they stand, then the
candidate, then the refusal a mutable release would meet:

```
┏━━ Deploying gh (live track, release v1.3.0) — dry run ━━━━━━━━━━━━━━━━━━━━━━━━
┃ dev (1.3.0+0123456789ab): dev-1.3.0.zip
┃ Heads: v1 → v1.2.0 (fedcba987654), v2 → v2.0.0 (13579bdf0246); latest v2.0.0
┃ Candidate: v1 → v1.3.0 (0123456789ab), from v1.2.0 (fedcba987654); latest stays v2.0.0 — v2 is the newest series
┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Nothing shipped, nothing recorded (--dry-run)
```

The series tags are lightweight tags written through the git refs API
(`contents: write`); an annotated tag of a series' name is not read as a
pointer. The latest designation is `gh release edit <tag> --latest`.
Because the designation is this channel's head, a project with a `gh`
channel cuts every release with `--latest=false`
([The cut](#the-cut)).

The channel also has a say at `dev package`. A tree it receives that
ships `dependencies.rb` and `deps.lock` is installed
[self-contained](dependencies.md#self-contained-trees)
by every lock that pins it, and the channel refuses one that is incomplete for
that install before it becomes an asset: the manifest without the lock
(or the reverse), a lock pinning no Ruby, no `exe/` to write launchers
for, or a `bin/<name>` an `exe/<name>`'s launcher would overwrite. The
refusal names the channel and each gap:

```
dev: channel 'gh' refuses the tree as it would ship: it ships dependencies.rb without deps.lock — a self-contained tree carries its lock beside its manifest
```

Add the missing file to the target's `files:`, or take the collision
out, and package again. A tree shipping neither file is a plain asset
and is accepted as it is. The install's own refusals on the host stay as
the last line of defence.

#### runners

A fleet repo ([The fleet](runners.md#the-fleet)) that declares a
`runners` channel over its `builder: fleet` target gets dev's fleet
publisher, no pin needed, as `gh` is reached. `dev deploy runners
--release <version>` converges the plan's runner groups at GitHub and
lands `dev runner apply` on every host the plan declares, through the
fleet repo's `dev-fleet.yml` — one run per host, on that host's
management slot. Releases only: the job downloads the plan from the
release, so a store artifact is refused. The channel lends `deploy` a
`--wait <span>` flag, how long the deploy watches the hosts' runs, and
`dev deploy status` reads each host back. The deployment's receipt
carries the fleet's inventory — its pools, their labels and reach —
which an adopter's `dev ci lint` reads to hold its workflows' `runs-on`
against ([An adopter's runs-on](runners.md#an-adopters-runs-on-dev-ci-lint)).
The whole of it is the runners doc's:
[Deploying the fleet](runners.md#deploying-the-fleet).

## The dependency graph

Each verb needs what the one before it leaves. The working verbs make
it: `run` and `package` build first, `release` packages at the tag.
`deploy` ships what a store or a release holds, possibly another host's,
and names the missing step rather than performing it. Every verb first needs a `targets:` this dev
can read: one it cannot (a key from a newer release) leaves the verbs
registered and refusing with the key named — upgrade dev (`dev up`), or
fix the declaration — so that `dev up` itself still runs ([dev.yml is
read by older devs](dev-yml.md#devyml-is-read-by-older-devs)).

What a target needs of the lock and of other targets is declared on it —
`deps:`, `exports:` and `depends_on:` ([Edges between
targets](dev-yml.md#edges-between-targets)) — and checked when `dev.yml`
loads: a group the lock pins nothing in, an edge admitting several
targets, a cycle, a cross edge its environment cannot execute, each
fails at `dev help`. The working verbs act on it:
`build` installs the target's closure and builds its edges first, each
where its own placement says; `run` and `package` make their target
through `build`; `dev up --target` and `dev deps install --target`
install the closure alone ([Installing for a
target](dependencies.md#installing-for-a-target)). A `--no-build`, or a
current artifact, skips the whole make. The image a target is placed in
is part of what it demands — `dev up --target X` pulls it — and the only
image that is: the closure's groups carry no image, so a host-placed
check naming the root group pulls no container. The build's placement,
not the closure, decides where the verb runs.

| Verb | Needs | When missing |
| --- | --- | --- |
| `build` | the build's environment: here, or on a host the remote dispatch reaches; the lock readable against dev.yml; for a target with no `builder:`, a git checkout to take the tracked files from | makes the rest: installs what the target's closure demands of the lock, builds each `depends_on:` first where it is placed; a lock unreadable at load leaves the graph unbound and the build refuses naming `dev deps update`; a host-placed build whose platform this machine is not is refused (`--runner` sends it elsewhere); an environment this machine is not goes to a runner, else to the project's container, which needs the engine up (`dev up`); a project root outside git is refused for a target with no `builder:`; a dependency's failure ends the build before the dependent's builder |
| `run` | a target with a `run:`; the build's stage; an environment that executes the build's platform: here, or on a host the remote dispatch reaches | a target without `run:` is refused by name; makes the stage as `build` does — install, dependencies, builder — every time, unless `--no-build` trusts the stage — which then must exist, or the refusal names the flag and the `dev build` to make it; a placement that cannot execute the platform (a host of another platform, a Linux image cross-producing win64) is refused naming the channel that ships the build to a host that can (`--runner` sends it elsewhere); the process's exit status is the verb's |
| `package` | a current build; a tree every channel accepting the build takes | makes it as `build` does — install, dependencies, builder — when the artifact is not current; `--no-build` trusts the stage; a channel's refusal of the tree as it ships names the channel and the gap, and nothing is written |
| `deploy <channel>` | an artifact per accepted (target, platform) in the store; a channel; the channel's environment; a protocol; to record, a repo `gh` reaches with `deployments: write` | "`dev package <target>` first"; a channel exists or `deploy` does not; a channel with no protocol is refused at load with both fixes; a record the forge refuses fails after the shipped lines |
| `deploy <channel> --release V` | release `V` cut, carrying an archive of each accepted build; `contents: read` for the download | "`dev release V` cuts it" for a tag with no release; a build the release has no archive of is refused; a download whose digest is not `release.json`'s is removed and refused |
| `deploy gh --release V` | the above; release `V` immutable; `contents: write` for the series tag and the latest designation | a store artifact is refused naming `dev release`; a mutable release is refused naming the repository setting; a refused ref write is the heads' error |
| `deploy --release V` | the above for every channel | stops at the first channel that refuses; name the channels to ship the rest |
| `deploy status` | a channel; a repo `gh` reaches | the forge's refusal is the command's error |
| `release` | a clean checkout on a branch with `origin`; the version not yet cut, or cut on HEAD (a resume); `release:` naming packageable builds; `contents: write` here, and on each host that packages (the job's token under the shipped workflow); a terminal or `--yes` | refuses before anything moves; releases each build at the tag from the host that packaged, so staleness cannot arise and no store is a waypoint; a build whose fact is not on the release at the tag's commit is refused before publishing; a tag pushed with no release, or a draft, is what the retry resumes |
| `release <version> <target>` | a clean tree whose `VERSION` reads `<version>`; `v<version>` with a release on the forge (the cut's draft, or one published); a build `release.targets` names; the lock readable against dev.yml, for the pins the build exports | refuses before anything is built; never creates the release, never publishes; a build already on the release at this build id is a probe; a published, immutable release refuses the upload naming the remedy; a lock unreadable at load refuses the upload naming `dev deps update` |

## Where a verb runs

A verb's seam — the builder, the launcher, the packager, the channel's
protocol — runs where the target's or channel's `environment:` places
it, under [the host rule](containers.md#the-host-rule): natively when
this machine is the environment, otherwise on a host that is.

### Where a check runs

`dev test` and `dev style` have no placement of their own: a check is a
target, and runs where that target's `environment:` places it, by
`run`'s rules. A check declaration names no `platforms:` when what it
exercises carries the platform: its `depends_on:` edge names it
(`depends_on: [cellbound-3d-editor-linux64]`), built first where that
target is placed, and the check's own image is the one it names. A
check that runs on one OS alone — an asset check over the Mac's tools —
names that platform (`platforms: [macos]`, `environment: host`) and is
refused by name on any other machine ([Consumption
catalog](dev-yml.md#consumption-catalog), shape 10). What
the check installs is its closure
([Edges between targets](dev-yml.md#edges-between-targets)): a lint
target over shell scripts pulls shellcheck and not the engine. A `test`
or `style` with `run:` instead of `target:` is a plain command and runs
where commands do ([Where commands run](dev-yml.md#where-commands-run)).

### Dispatch resolution

At load, every build is bound to the environment named for it; what the
environment produces is not checked there — an image produces what the
project placed in it ([Two platforms](dev-yml.md#two-platforms)). `host`
produces the platform this machine is, which is checked when a verb asks,
since the same `dev.yml` loads on a Mac and a Linux box. A cross edge — a
`depends_on:` naming a target of another platform — is checked at load,
against the consumer's environment: an image executes its own OS's
platform, a host placing a platform-bound build is a host of that
platform, so the answer is the same on every machine ([Naming the target
depended on](dev-yml.md#naming-the-target-depended-on)). The dependency's
own placement is not asked: `dev build` makes it where that placement
says, and the consumer's build runs the stage.

When a verb runs, for the selected build:

1. **Is the target bound?** When the lock could not place the builds at
   load (a lock written by another dev's template, a group `deps:` names
   that the lock does not pin), `dev help build` lists the builds without
   an environment column and the verb refuses until `dev deps update`
   re-locks.
2. **Can this host produce the build?** A host-placed `linux64` build on
   a Mac is refused and marked `(linux64 only)` in the listing. Skipped
   under `--runner` and `--container`: that host produces it, not this
   one. For `run` the question is whether the placement **executes** the
   build's platform — the host when it is that platform, an image when
   its OS is, never an image cross-producing another OS's build — and
   the refusal names the channel that ships the build to a host that
   can ([`dev run`](#dev-run)).
3. **Where does the seam run?**

| Placement | This machine | Runs |
| --- | --- | --- |
| any | `--runner` and `--container` both given | refused: one host per verb |
| any | `--runner <label>` | **remote** to that label, whatever the placement |
| `host` | `--container` | refused: a host-placed build has no image to run in |
| `host` | any | **native** |
| image *I* | `--container` | **remote** to the project's container of *I*, even on a host that could build natively |
| image *I* | provisioned from *I* (the box, a hosted runner), or inside *I*'s container | **native** |
| image *I* | neither; inside an Actions job | **remote** to the project's **container** of *I* — the two runner rows below are not read, and GitHub is not asked about runners with the job's identity |
| image *I* | neither; `lifecycle.runner` set | **remote** to that label |
| image *I* | neither; the repo's enrolled runner online | **remote** to the enrolled runner |
| image *I* | neither; nothing standing | **remote** to the project's **container** of *I*. The container is brought up by `dev up`; a verb that reaches for it while the engine is down is refused before anything is pushed. |
| any | inside an Actions job, and `--runner` named one | refused: a job never dispatches a job |

**The enrolled runner** is what bare `dev runner register` makes: a runner
at the repo's scope carrying the repo's name as label. It is available
when the Actions API lists one online; busy counts, offline does not, and
GitHub being unreachable is an error rather than "no runner". See
[Runners](runners.md#the-enrolled-runner).

`dev help build` shows the resolution as an environment column: `host`;
`cellbound-3d-linux` when this machine runs it natively;
`cellbound-3d-linux (remote)` when the verb would leave. Which host is
decided when the verb runs; help never asks the forge.

### The remote dispatch

A verb that leaves the machine:

1. is refused, before anything leaves, by a host that cannot take it:
   a runner asked from inside an Actions job, a container whose engine
   is down;
2. delivers the working tree to the host — a runner is pushed a
   snapshot branch ([the sync step](#the-sync-step)); the container
   mounts the checkout itself ([in the container](#in-the-container));
3. prints one dim line — `→ on <runner>, snapshot <sha>`, or `→ in
   <image> (container), the checkout, mounted` — so the next output is
   known to be another host's;
4. runs the verb there and returns with its verdict;
5. on a runner, deletes the branch.

**On a runner**, dev dispatches its generic workflow on the snapshot
branch. The project copies the stub verbatim from
`share/workflows/dev-lifecycle.yml` to `.github/workflows/dev-lifecycle.yml`
and commits it; a dispatch that finds it missing refuses before anything
is pushed and names the `cp`, and one that finds a copy dev rendered
under its marker first line (`# carried from dev <version> — …`,
[agents.md — The plan workflow stub](agents.md#the-plan-workflow-stub))
at another dev version refuses naming both versions; a copy without the
marker is the repo's own and dispatched as it is. The stub declares the
inputs, grants the job `contents: write`,
and calls the body — `d3mlabs/dev/.github/workflows/dev-lifecycle.yml@v0`,
`v0` being dev's own series tag, moved by `dev deploy gh` from each dev
release — so the job a project runs is the one the release on its box
shipped with, and a change to the job reaches every adopter on the next
dispatch after that release, with no copy to refresh. Only
`workflow_dispatch` triggers the stub, so a snapshot push alone runs
nothing. Its inputs:

| Input | Carries |
| --- | --- |
| `verbs` | one or several dev invocations, comma-separated, as typed after `dev` (`package cellbound-3d-win64-dev --no-build`). The job word-splits each, so a word carrying a comma or whitespace (a `dev run … -- -ExecCmds="Automation RunTests"`) is refused before anything is pushed; the container's `docker exec` takes any word |
| `runner` | the label the job demands beside `self-hosted` |
| `fetch` | whether to upload the packaged artifact as a workflow artifact named after the build |

The job checks out the snapshot branch without cleaning the tree
(`clean: false`: on a persistent runner the checkout is the build's
working tree, and its ignored build state is the warmth the next run
starts from), brings dev to the tap's version — up or, after a
rollback of the tap, down — and runs `dev up` (`d3mlabs/dev/up`), then
the verbs, and ends
with `dev cache gc` whatever the verbs concluded (`if: always()`): the
run is the moment the host's store grew, and a box that runs only these
dispatches is trimmed by nothing else
([Data root](data-root.md#dev-cache-gc)). The run
is located by its branch (unique to the dispatch),
polled for up to a minute while GitHub registers it, and `gh run watch`
streams it to the terminal; the dispatch prints the run's page first. A
run that does not complete successfully is the verb's failure, naming the
verb, the label, GitHub's conclusion and the page.

<a id="in-the-container"></a>
**In the container**, the verb runs by `docker exec` into the project's
persisted container (a one-shot `docker run --rm` for a non-persisted
image). The checkout is bind-mounted into the container **at its own
host path** and is the working directory, so `dev <verb>` runs over the
same tree the operator edits — uncommitted changes, ignored build state
(`Intermediate/`, `Binaries/`, the DDC) and all — and every absolute
path a build tool records reads the same from both sides. Nothing is
pushed, no token is needed for the tree, and a Mac with no network
builds in its container. The one thing the host's checkout does not
share is `.shadowenv.d/`: its lisps bind the host's interpreters, so the
container has its own, nested under `.shadowenv.d-container/` (ignored,
written by `dev up` inside), which shadowenv inside is pointed at. The container's exit status is the verdict,
and its output is the terminal's directly.

**The invocation** the host runs is the one typed, with the target fully
qualified (never a partial name the host would resolve differently), the
seam's flags kept (`--no-build`; `deploy`'s `--allow-stale`,
`--dry-run`) and the dispatch's consumed (`--runner`, `--container`,
`--fetch`). `release <version> <target>` crosses as those two words, the
target fully qualified.

**`--runner <label>`** forces the remote dispatch to that label whatever
the placement: a pool the org enrolled, another repo's runner, the repo's
own. **`--container`** forces the project's container the same way, to
check the image from a host that could build natively. **`lifecycle.runner`**
(`dev config set lifecycle.runner <label>`, or `DEV_LIFECYCLE_RUNNER`) is
the standing form, read before the enrolled runner. None of the three is
consulted while the verb can run natively.

#### `--fetch`

By default the artifact stays in the store of the host that packaged it,
and that host deploys from its own store. `package --fetch` brings the
archive, a split set's parts and `build-id.json` back into this
machine's store directory for the build: from a runner, as the workflow
artifact the job uploaded; from the container on a Mac, by `docker cp`.
On a Linux host the container's data root is the host's, so the
artifact is already there. The fetched files replace those of the same
name the directory already held, so fetching a build again brings the
latest package of it; a staged tree there stays. A release needs none of this: `release
<version> <target>` puts the archive on the GitHub release from the
host that packaged it, and the cut reads the forge.

The flag crosses with the verb. A runner's dev runs the same `package
<target> --fetch`, so a target it packages in its container is brought
into the runner's own store first, and the job uploads from there; the
dev the container runs ignores the flag, having no store above its own
to bring the artifact from. The job fails when `--fetch` was asked and
its verbs named no artifact to upload, instead of ending green with
nothing to download. After the download, `package` refuses when this
machine's store holds no artifact of the build.

**What a job writes to the forge, it writes as the job.** The host's
gh identity — a box's runner user, a Mac slot's `.env` — is a machine
user's that reads the private pins the lock names and writes nowhere
([runners.md](runners.md#linux-the-runner-user)), and `dev up` runs
under it. The verbs step runs under the job's own token instead: the
shipped workflow declares `permissions: contents: write` and sets
`GH_TOKEN: ${{ github.token }}` on that step alone, so `release
<version> <target>`'s uploads and `deploy gh`'s ref writes land on this
repository as the job, and a token that can write is minted only by a
`workflow_dispatch` the operator asked for. A project carrying a copy of
the workflow from before this grant sees the upload refused with the
forge's 403; the remedy is copying the shipped file over it again.

**A verb inside an Actions job never dispatches to a runner.** The
resolver does not read `lifecycle.runner` or look the enrolled runner up
from inside a job — the job's identity may not even be allowed to list
the repo's runners — so a job on a host not provisioned from the image
runs the verb in the project's container of it, over the job's own
checkout mounted, the way `dev up` already installs that container's
dependencies. Only `--runner` named from inside a job still resolves to
a runner, and the runner transport refuses it — naming the runner it
would have left for — rather than dispatching onto itself or between two
runners forever.

### The sync step

What a runner builds is the operator's working tree, uncommitted changes
included. The one transport a runner has to it is the project's GitHub
remote; the container needs none, since it mounts the checkout. Before
a dispatch to a runner:

1. **Refuse while nothing has left the machine** if a project workflow
   would run on the push. An `on: push` with no `branches`,
   `branches-ignore` or `tags` filter fires for every branch; the refusal
   names every such workflow and both fixes: `on: push: branches: [main]`,
   or `branches-ignore: ['dev/build/**']`. Without this, every remote
   `dev package` would also be a CI run on a tree nobody committed.
2. **Commit the working tree through a temporary index.** HEAD, the
   branch and your own index never move. A clean tree snapshots to HEAD
   itself, so the artifact the host stamps names the commit you are at.
   The commit works on a host with no `user.*` configured.
3. **Push** the commit to `dev/build/<runner>/<utc instant>-<nonce>` on
   `origin` (`dev/build/cellbound-3d/20261105T173000Z-a1b2c3`), with
   `--force` and `--no-verify`: the namespace is dev's, and a pre-push
   hook guards the project's branches, not a throwaway one.
4. **Run the dispatch**, then **delete the branch**, however the dispatch
   ended. The delete is best-effort: a dispatch that succeeded is not
   failed by a lost connection afterwards.

A branch that outlives its dispatch (a killed dev, a lost connection, a
read-only credential) is pruned by `dev cache gc` once older than seven
days, read from its name ([Data root](data-root.md#dev-cache-gc)). Only
runner dispatches mint branches; the container mints none.

A snapshot-branch build is unreviewed code running on the host as its
job user: the same trust a self-hosted runner already extends to the
repo's own branches.
