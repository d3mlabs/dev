# Data root

Everything dev downloads, builds or caches lives under one directory, the
**data root**. A host is warm when its data root already holds what the
lock names; `dev up` installs only the difference.

## Location

| Host | Data root |
|---|---|
| `DEV_DATA_ROOT` set | that path |
| Linux | `/var/lib/dev` |
| macOS | `/Users/Shared/dev` when it exists (a host with a job identity), else `~/.dev` |
| inside a container | `/var/lib/dev` — the host's root bind-mounted on Linux, a named volume on a Mac |

Per-user mutable state (`~/.dev/state`) stays in the home directory and is
never shared.

### The Linux root is shared

`/var/lib/dev` is owned by whoever ran `dev up` first, in group `dev`,
mode `2775`: every user in the group writes it, and the setgid bit keeps
new entries in the group. On a host whose root is absent, `dev up` asks
for sudo once, creates the group and the directory, adds you to the group,
and moves `~/.dev` into it (except `state`). A root you cannot write
belongs to another identity; dev names the fix (`usermod -aG dev <user>`
and a new login) and never re-owns it.

What dev itself writes is group-writable (a `002` umask). What a tool dev
spawns writes follows the tool — `cp -a` keeps its source's modes, a
toolchain its own umask — and only the owner can change a mode, so where
a tool writes into the root for dev, dev opens the result to the group
afterwards, as the writer: a build's stage after the builder returns
([`dev build`](lifecycle.md#dev-build)). An entry left without the
group's write bit is reported, with its owner and mode, by the next user
who has to remove it.

Everything in the store embeds absolute paths — Unreal's build state is
warm only at the path it was compiled at, venvs record theirs — so one
tree must read the same from every account that builds on the host.
Design notes:
[ADR-0008](DECISIONS.md#adr-0008--a-data-root-belongs-to-a-build-host).

## Layout

| Path | Contents |
|---|---|
| `gh/<owner>/<repo>/<version>/` | GitHub release trees |
| `gh/<owner>/<repo>/<platform>/<version>/` | GitHub release trees of a per-platform asset (`assets:` with `{os}`/`{arch}`): one per host platform, `linux-x86_64`, `darwin-arm64` |
| `steam/<app id>/<version>/` | Steam depots |
| `wwise/<sdk>/` | Wwise SDK cache |
| `cmake/<host>/<path>/<sha>/` | CMake source checkouts, linked from `build/_deps/<name>-src` |
| `egs/<name>/<digest>/` | Epic's BuildPatchTool |
| `venv/<project>/<host\|container>/<keg>/` | Project venvs |
| `cache/<sha256>` | Content-addressed downloads (tarballs, mod archives) |
| `tool-caches/<tool>/` | Download caches handed to bundler, brew and pip |
| `artifacts/<project>/<target>/` | The lifecycle store: a build's stage, archive and `build-id.json` ([below](#the-lifecycle-store)) |
| `artifacts/<project>/.<channel>/` | A deploy channel's scratch |
| `artifacts/<project>/.releases/v<version>/` | A release's assets as the forge has them |

Trees are keyed by version and immutable: two projects locking the same
release share one tree, and switching branches never reinstalls. A tree is
published atomically (staged, then renamed), so two installers of the same
version never collide and a running job never sees a half-written tree. A
tree is published when its version dir carries the integration's marker
recording the version; a version dir without one — a tree an earlier
install never finished, a marker from another version — is stale: the next
install says so, replaces it, and refuses, naming the path, when what is
there is not its to replace (another identity's directory). An install
that reports a tree in place and then finds none to activate refuses the
same way rather than activating nothing. `dev deps path <target>` answers
where a tree is.

Tool caches are the tool's: dev names the location (`BUNDLE_USER_CACHE`,
`HOMEBREW_CACHE`, `PIP_CACHE_DIR`) and never reads or writes inside it. A
gem the host fetched is already cached when the container's `bundle
install` runs.

## The lifecycle store

The lifecycle verbs ([Lifecycle](lifecycle.md)) keep their state under
`artifacts/<project>/`, keyed by the project's dev.yml `name`, so one host
serves every checkout of a project:

```
artifacts/<project>/
  <target>/                       one directory per build, overwritten in place
    stage/                       the builder's output, what the packager reads
    <target>.<ext>                the archive (zip, tar.zst, gem, …)
    <target>.tar.zst.00, .01, …   a split archive's parts, and
    <target>.MANIFEST             the part list that stands for the archive
    build-id.json                what the archive was packaged from
  .<channel>/                    a publisher's scratch
  .releases/v<version>/          a release's assets as the forge has them
    <target>-<version>.<ext>      the archives under their release names
    release.json
```

What each verb reads and writes there:

| Verb | Reads | Writes |
|---|---|---|
| `build` | — | `<target>/stage/`, emptied first |
| `package` | `build-id.json` (to skip the build when current), `stage/` | the archive, then `build-id.json` last — a directory without one is unpackaged |
| `deploy <channel>` | the archive, `build-id.json` | `.<channel>/` as its publisher needs |
| `deploy <channel> --release V` | `.releases/vV/`: what is there and verifies is not downloaded | `.releases/vV/`: `release.json` fresh, the missing or failing archives |
| `release V` | `stage/` and `build-id.json` through `package` | `.releases/vV/`: the archives hard-linked under their release names, `release.json` beside |
| `package --fetch` | — | the archive and `build-id.json`, from the remote host's store |

An artifact is **current** when `build-id.json` says it was packaged from
a clean tree at the commit the checkout is at now. `package` skips the
build and re-archives the stage for a current artifact, so the stage is
the product of the current build rather than scrap; `deploy` refuses a
stale one without `--allow-stale`. A dirty tree is never current.

`.releases/v<version>/` is a cache of the GitHub release: `release` links
the archives there as it attaches them (a hard link to the slot's file —
zero bytes, and the slot's next packaging replaces its file rather than
rewriting it, so the release keeps what was attached), and `deploy
--release` downloads there what is missing and verifies every file against
`release.json`, so a release fanned out over several channels, or deployed
from the host that cut it, crosses the wire at most once. A file that does
not verify is deleted and fetched again.

## dev cache status

```bash
dev cache status [--ttl <span>] [--sizes]
```

What the data root holds and what `dev cache gc` would do with each
entry, read by gc's own rules so the two agree:

```
Data root /var/lib/dev on /dev/sdd: 357 GiB used, 600 GiB free
Trees (ttl 7d)
  gh/d3mlabs/unreal-engine/5.8.0-wine-8             root: this checkout's deps.lock
  gh/d3mlabs/unreal-engine/5.8.0-wine-9             root: the default branch's deps.lock
  gh/JPDuchesne/satisfactory-mod-base/v1.4.0        mounted: dev-snappy-linux
  gh/d3mlabs/unreal-engine/5.8.0-wine-7             leased: d3mlabs-cellbound-3d-48817837576-1-build-game
  gh/JPDuchesne/unreal-engine-css/5.6.1-css-91      used 2d ago
  gh/satisfactorymodding/UnrealEngine/5.6.1-css-87  used 41d ago — next gc removes it
Tool caches: brew, bundler, pip  (kept unless dev cache gc --tool-caches)
Artifacts under /var/lib/dev/artifacts/cellbound-3d
  cellbound-3d-win64-release  current at 1a2b3c4d5e6f (1.2.0+1a2b3c4d5e6f)
Releases under /var/lib/dev/artifacts/cellbound-3d/.releases
  v1.2.0  written 12d ago — next gc removes it
Not dev's: images 75.2GB (60.1GB (80%) reclaimable), build cache 0B (0B reclaimable) — docker image prune -a, docker builder prune
```

Every published tree in the store appears, base by base, with the
reason it stays or the word that the next gc removes it. The two locks
are read as gc reads them, the default branch's through gh; when that
one is out of reach the report says so first and judges by this
checkout's lock alone. `--ttl` previews another TTL's verdicts — `--ttl
0` shows what a gc at zero would leave. `--sizes` adds a size column
from `du`, the slow part on a large store, and is off by default. The
last line is docker's own accounting, which dev does not reclaim beyond
the lock's image tags.

## dev cache gc

```bash
dev cache gc [--ttl <span>] [--tool-caches]
```

Reclaims, across the whole data root, what the next job on this host
will not need: a tree stays for one of three reasons, and goes
otherwise.

- **A lock roots it.** Two locks: this checkout's `deps.lock`, and the
  project's `deps.lock` at the default branch's tip on the remote, read
  through `gh api` when gc runs. The second is what a job landing on this
  host most likely needs, whether or not the host built main lately. When
  it cannot be read (no gh, no auth, no network) gc says so and roots this
  checkout's lock alone.
- **A job holds it.** A running container mounts it, or a CI job on
  another slot of this host leased it. `dev up` and every install leave a
  lease file (`.dev-lease-<repository>-<run>-<attempt>-<job>`) in each
  tree they bind under GitHub Actions; the job's own `dev cache gc` at its
  end releases its leases, and a lease older than a day holds nothing,
  which covers a job that died without reaching gc.
- **It was used within the TTL.** Every bind of a tree touches its marker
  file; a tree whose marker is older than the TTL is unused. The default
  is seven days; `--ttl 2d`, `--ttl 12h` and `--ttl 30m` set another, and
  `--ttl 0` keeps only what a lock roots or a job holds.

The same pass visits every base in the store — a tree of a project this
host no longer builds goes once it is past the TTL — and the rest of
the cache beside the trees:

- **Staging** — a `.staging-*` directory older than an hour is a killed
  install's and is removed; a younger one is an extract in progress.
- **Artifacts** — a build directory whose `build-id.json` is not of a
  clean tree at the checkout's commit (another commit, or a dirty tree),
  removed whole, stage and archive: the next `package` empties it anyway.
  A directory named for a build no target declares (a renamed or removed
  target) is removed too. The **current** artifact is kept whole, stage
  included — `package` at the same commit reuses it and skips the compile
  — and so is a stage no `build-id.json` vouches for either way (`dev
  build` done, `package --no-build` still to come). Outside a checkout
  nothing is known to be stale and every artifact is kept.
- **Release downloads** — `.releases/<tag>/` written longer ago than the
  TTL. Each is the GitHub release's assets, which `deploy --release`
  downloads and verifies again when needed.
- **Image tags** — every tag of a pinned image's repository other than the
  lock's, unless a running container uses it.
- **Stale prefix volumes** — Linuxbrew volumes whose name carries no host
  user, unless a container still mounts one.
- **Tool caches** — left alone by default; dropped whole with
  `--tool-caches`. Losing one costs a re-fetch, never correctness.
- **Snapshot branches** — `dev/build/<runner>/<id>` branches on `origin`
  older than seven days, left by a runner dispatch that died (the
  container mounts the checkout and mints none). An `origin` that cannot
  be reached is reported and skipped.

Nothing gc reclaims is warmth: a toolchain's incremental state is in the
checkout (`Intermediate/`, the persisted container) or in a tree a lock
roots, both of which gc leaves alone. Gem homes and a channel's scratch
(`.<channel>/`) carry no marker and are left alone; a project whose
dev.yml declares no `targets:` has no store, and its artifacts half does
not run.

A workflow or cron only schedules `dev cache gc`. The lifecycle workflow
dev ships (the body every adopter's `dev-lifecycle.yml` stub calls) ends every job with it,
`if: always()`, since the run is the moment the host's store grew — a box
that runs only lifecycle dispatches is trimmed by nothing else. A
hand-written CI job on a self-hosted runner does the same. When disk is
short on a box, `dev cache gc --ttl 0` from any checkout there frees
everything but the two locks' trees and what jobs hold.

### WSL2 gives the space back on shutdown

On WSL2 the distribution's disk is a VHDX on the Windows side. Space a gc
frees inside the distribution reaches the Windows drive when the
distribution shuts down: run `wsl --shutdown` from Windows after the gc,
then start the distribution again. A distribution that stays up holds the
freed blocks until then, so the Windows drive can read nearly full while
`df` inside the distribution reads half empty.

Do not run `wsl --manage <distro> --set-sparse true` or `Optimize-VHD`.
The VHDX of a current WSL install is already sparse, which is what makes
the shutdown return the space; `--set-sparse` is refused without
`--allow-unsafe`, and `Optimize-VHD` refuses a sparse disk.
