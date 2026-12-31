# Dependencies

`dependencies.rb` declares what a project needs; `deps.lock` pins every
declaration to an exact version; `dev up` installs what the lock names.

## The contract

`dev up` and `dev deps install` read the lock and never resolve: they
install what it names, or refuse. `dev deps update` is the one verb that
writes the lock; bare, it moves every pin to the newest version its
declaration admits, and `dev deps update <name>` moves one declaration
while every other pin stays. `dev deps check` reports the state of the
three (manifest, lock, installed) and changes nothing. Whatever is stale
is a message naming the verb that fixes it, never an action taken on the
reader's behalf.

## The cycle

1. Declare in `dependencies.rb`.
2. `dev deps update` resolves the declarations and writes `deps.lock`.
   Commit both.
3. `dev up` installs the lock on this machine and activates it for the
   project's commands.

After editing `dependencies.rb`, run `dev deps update` before `dev up`;
every command warns (errors in CI) while the manifest and lock disagree.

## Three levels of adoption

Take whichever you need:

1. **Commands only** — a `dev.yml`, no `dependencies.rb`. dev runs your
   scripts and touches nothing else.
2. **A pinned interpreter** — `dependencies.rb` with only
   `ruby "4.0.6", tap: "d3mlabs/d3mlabs"`. dev installs that Ruby and
   every command runs under it. Your Gemfile stays yours.
3. **Managed dependencies** — gems, formulae, engine archives and so on in
   `dependencies.rb`. dev generates the `Gemfile` from `gem` declarations
   and installs everything from the lock.

## Declaring

```ruby
require "dev/deps"

Dev::Deps.define do
  ruby "4.0.6", tap: "d3mlabs/d3mlabs"  # the project Ruby, from that tap's ruby@X.Y.Z formulae
  python "3.12"                # optional: a Python and a project .venv
  gem "cli-ui"                 # ungrouped: the root group, `project`
  tap "d3mlabs/d3mlabs"        # a brew tap formulae below may come from

  image "snappy-linux", from: "ghcr.io/d3mlabs/unreal-engine-build-base:ue5.8-3" do
    apt "winbind", "dos2unix"
  end

  group :build do
    brew "cmake"
    brew "llvm", "~22"
    env :ci do
      brew "shellcheck"
    end
  end

  cmake "boost", url: "https://example.com/boost-1.90.0.tar.gz", tag: "boost-1.90.0"
  cmake "cereal", github: "USCiLab/cereal", tag: "v1.3.2"

  group :test do
    cmake "googletest", github: "google", tag: "v1.17.0", cmake_targets: ["gtest", "gmock"]
    luarocks "luaunit", ">= 3.5"
  end

  host :darwin do
    group :anatomy do
      pip "totalsegmentator", ">= 2.0"
    end
  end
end
```

### Directives

Every directive that declares a package takes an optional requirement as
its second argument, in semver range syntax: `"4.0.1"` is exactly that
version, `"^1.2"` is any 1.x from 1.2.0, `"~18"` is any 18.x, `">=2 <3"`
is a range. Without one the directive asks for any version, and
`dev deps update` locks the highest the channel publishes.

| Range | Means | Reads as |
|---|---|---|
| `1.2.3`, `=1.2.3` | exactly 1.2.3 | — |
| `^1.2.3` | `>=1.2.3 <2.0.0` | compatible: the leftmost non-zero segment holds (`^0.2.3` is `>=0.2.3 <0.3.0`) |
| `^1`, `^1.2` | `>=1.0.0 <2.0.0`, `>=1.2.0 <2.0.0` | the same, over a partial version |
| `~1.2.3` | `>=1.2.3 <1.3.0` | patch range: the last written segment's parent holds |
| `~1`, `~1.2` | `>=1.0.0 <2.0.0`, `>=1.2.0 <1.3.0` | the same, over a partial version |
| `>=1.0.0 <2.0.0` | both | comparators (`= > >= < <=`), whitespace or a comma between |

A version is semver's — `MAJOR[.MINOR[.PATCH]][-prerelease][+build]` —
for `^` and `~`, which bump it; a comparator or an exact takes the
channel's own version shape as written (brew's `3.11.4_1`, pip's
`3.0rc1`). A prerelease (`2.0.0-rc.1`) is a candidate only where a term
names a prerelease of that very release (`>=2.0.0-0`); `^1` never picks
`2.0.0-rc.1`, and a bare directive never picks a prerelease at all.
bundler's `~>` is not a range here: `dev up` refuses it naming the
spelling it maps to (`~> 1` → `^1`, `~> 1.2` → `^1.2`, `~> 1.2.3` →
`~1.2.3`); the Gemfile dev generates is where bundler's grammar is
written. Some directives also take the channel's own
spelling as a keyword (`brew "llvm", version: "18"`, `gh ..., tag: "v1.0"`);
a directive given both refuses.

A channel that cannot pick among versions refuses a range when the lock is
written, naming what it takes: a cask takes no requirement, a Steam app
takes none or an exact `buildid:`, and a formula brew has one version of
takes none or that version.

| Directive | Declares | Installed by |
|---|---|---|
| `ruby "X.Y.Z", tap: "owner/repo"` | The project Ruby: a brew row by another verb. `"4.0.6"` exact, `"~4.0"` highest 4.0.x at lock time, `"4.0"` any 4.0.x. `tap:` is required — homebrew/core publishes no `ruby@X.Y.Z` family — and names the tap publishing it, as on a brew row; it registers the tap, so no `tap` line is needed. A line without it is refused at load. Ungrouped or inside a group ([Groups](#groups)). With a `ruby` pin anywhere in the manifest, a `brew "ruby"` or `brew "ruby@N"` row anywhere in it — a `host` or `image` block included — is refused at load naming both rows: the brew activation file is written after the Ruby's and its prepend lands first, so the formula's Ruby would run against the pin's gems. The same holds for `python "3.12"` beside `brew "python"` or `brew "python@3.12"`. A target that runs on the pin reaches it through the `project` group. | brew, from the tap's `ruby@X.Y.Z` formulae |
| `python "3.12"` | The project Python and a `.venv` built on it. Ungrouped or inside the group whose `pip` pins need it. | brew (`python@3.12`), then `venv` |
| `gem "name" [, "req"]` | A gem. The requirement is written into the generated `Gemfile` as the comparators it means (`"^1.17"` → `">= 1.17.0", "< 2.0.0"`); dev generates `Gemfile.lock`. A group becomes a bundler group. Other keywords (`require:`, `git:`) are gem options. | `bundle install` |
| `brew "name" [, "req"] [, version:]` | A formula, chosen among the versions brew publishes for it and its `name@N` siblings. `brew "llvm", "~18"`, `brew "llvm", version: "18"` and `brew "llvm@18"` are the same declaration. `cask: true` declares a cask by its whole name (`brew "temurin@21", cask: true`), which takes no requirement. | `brew install` at the locked version |
| `tap "owner/repo" [, url:]` | A tap formulae may come from. | `brew tap` |
| `gh "name" [, "req"], github: "owner/repo", tag: \| sha: [, assets:]` | A GitHub release by `tag:` (the tag as spelled), by a requirement over the repo's version tags (`"^3.11"`, a leading `v` read past), or a commit by full 40-hex `sha:`. One of the three is required; a gh pin never floats to the latest release. A requirement resolves among the repo's **deployed** releases where it keeps series heads — a release at or before the version its series tag `v<major>` points at, what `dev deploy gh` moves and an adopter's `@v1` resolves — and to the greatest satisfying tag where it keeps none; `tag:` names a release, deployed or not ([Series heads](#series-heads)). The row is one of two shapes. With `assets:`, the upstream's published archives, selected by glob — a zip, a `.tar.gz`, or a `.tar.zst` (whole or split); for a release that ships one archive per platform, the glob names the installing host with `{os}` and `{arch}` (dev's spelling: `darwin`/`linux`/`windows`, `x86_64`/`arm64`) and `os:`/`arch:` map dev's spelling to the upstream's (`assets: "DepotDownloader-{os}-{arch}.zip", os: { darwin: "macos" }, arch: { x86_64: "x64" }`) — each host installs its own asset into a tree keyed by its platform, while the lock records every asset of the tag. Without `assets:`, the source tree at the tag or commit, published as-is ([Materialization leaves the manifest](#materialization-leaves-the-manifest)); a `sha:` pin has no release, so it is always a source tree. A tree carrying its own `dependencies.rb` and `deps.lock` is installed self-contained ([below](#self-contained-trees)). `carries: :workflows` renders the tree's `workflows/` into the repo's `.github/workflows/` at `dev deps update` ([Carried workflows](#carried-workflows)). | download into the store |
| `cmake "name" [, "req"], github:/url:, tag:/branch:/commit: [, cmake_targets:, cmake_namespace:]` | A CMake source dependency, linked at `build/_deps/<name>-src`. `tag:` and `branch:` name a ref; a requirement ranges over the repo's version tags; `commit:` is a full 40-hex SHA. `cmake_targets:` and `cmake_namespace:` shape the generated `deps.targets.cmake`. | checkout into the store |
| `luarocks "name" [, "req"]` | A rock. Transitive deps resolved by luarocks at install. | `luarocks install` |
| `pip "name" [, "req"]` | A package in the project venv, chosen among the releases pip can install (yanked and file-less releases are not candidates); `~2.0.3` reads as pip's `~=2.0.3`, and a pre-release is picked only where the requirement names one (`">=0.22"` never locks `0.27.0rc1`; `">=0.27.0rc1"` does). Transitive deps resolved by pip at install. Needs `python`. | `pip install` |
| `ficsit "ModRef" [, "req"] [, version:] [, targets:]` | A Satisfactory mod from SMR. `version:` is the same requirement under the keyword SMR writes it as (`version: "^3.12.0"`). Bare, the pin locks every target the mod publishes — the client and the two dedicated servers; `targets:` narrows it ([Dependency targets](#dependency-targets)). | download |
| `steam "name" [, "= buildid"], app: [, branch:, buildid:, targets:]` | A Steam app or depot via SteamCMD, following `branch:` (default `public`). `buildid:` asserts the branch is still at that build. The pin is one depot under one target name: the one `targets:` names, else the dependency on `linux64` (`SatisfactoryServer-linux64`) — Steam publishes no list of depot platforms to lock every one of. | `steamcmd` |
| `egs` | Epic's BuildPatchTool. Pinning it gives the project a `deploy egs` channel. | download |
| `xcode "26.1.1"` | The Xcode toolchain. macOS only. | `xcodes install`; publishes `DEVELOPER_DIR` |
| `wwise "Wwise", sdk:, integration:, ue: [, packages:, deployment_platforms:]` | The Wwise SDK with its Unreal integration. | `wwise-cli` |
| `image "name", from: do … end` | A build environment image. See [image](#image). | docker, see [Containers](containers.md) |
| `register :verb, Klass` | A project-local integration. See [Custom integrations](#custom-integrations). | yours |

`github: "org/repo"` expands to the repo URL. `github: "org"` alone appends
the dependency name as the repo.

Which directive a new dependency should use, and when something is
repackaged into the org tap instead: [deps-channels.md](deps-channels.md).

### Materialization leaves the manifest

A directive says what the project depends on, never how the fetched
bytes are transformed: an integration fetches, verifies and places
(unpacking an archive is placing), and the manifest holds no recipe. A
`gh` row is the upstream's published archives or its source tree as-is;
anything that builds the tree — an engine compiled from source, a
`.Build.cs` wrapper written beside a fetched library — is a `dev.yml`
target with a `builder:` whose `deps:` names the row's group
([dev-yml.md](dev-yml.md)). The builder runs where a build runs, in an
environment, with edges to what it needs; a recipe in the manifest had
none of those.

The manifest has no keyword for a step dev runs over a fetched row: a
`gh` row with no `assets:` is the source tree as-is, and a row carries no
hook.

### Scoping a declaration

Five independent axes:

| Axis | Values | Meaning |
|---|---|---|
| `group` | any symbol (`:project`, `:test`, `:build`, …) | Purpose. Selected at install with `--group` / `--except`. |
| `env` | `:ci`, `:dev` | The execution context. `env :ci do … end` inside a group. Detected from the `CI` variable. |
| environment | `host :darwin do … end`, `host :linux do … end`, `image "name", from: do … end` | Where the dependency is installed. A row inside a block is installed in that environment: on a host of that OS, or in the image's containers and the hosts provisioned from it. A row outside every block is installed everywhere. Every row is locked, whatever environment runs `dev deps update`. |
| `targets` | target names (`["SML-server-linux64"]`) | Which of the dependency's published variants the pin locks. Per declaration; unspecified is every one ([Dependency targets](#dependency-targets)). |
| `carries` | `:workflows` | What of the package's tree this repo carries into its own: its workflow callers, rendered to `.github/workflows/` by `dev deps update`. Per declaration; unspecified is nothing ([Carried workflows](#carried-workflows)). |

An environment block holds rows and groups alike; `group` and `env` nest
inside it, and blocks do not nest in one another. The same dependency
declared in several blocks is one pin, held in each of them (the lock
records the set), and the rows must ask for the same thing; a bare row
among them holds the pin everywhere. The shapes this gives a manifest,
from a universal row to a dependency split per platform, are the
[Placement catalog](#placement-catalog).

Nothing installs first because of its group's name; install order follows
the lock's dependency graph.

### Dependency targets

What a dependency publishes are its **targets**, named as `dev.yml` names
the project's own: `<dependency>[-<role>][-<platform>]`. A ficsit mod
publishes three — `SML-win64` (the client), `SML-server-win64` and
`SML-server-linux64` (the dedicated servers); a dependency with one
universal artifact (a gem, a source tree) has one target, named by the
dependency alone.

A row with no `targets:` locks every target the dependency publishes, as
a row outside every environment block is held everywhere. `targets:` is
a list of names that narrows it:

```ruby
ficsit "SML", version: "^3.12.0"                                    # every published target
ficsit "SML", version: "^3.12.0", targets: ["SML-server-linux64"]   # the Linux server alone
```

A name that is not the row's dependency (`targets: ["AreaActions-win64"]`
on `ficsit "SML"`) is refused at load. A named target no version
publishes is refused when the lock is written, naming what each version
does publish; a version that has dropped a named target is not a
candidate, so the newest version still publishing it is the one locked.
The same dependency declared in several groups locks the union of their
`targets:`, and a bare row among them widens the union to every target.

The lock stays universal: every locked target carries its own hash, and
which of them an install fetches is decided where it runs. A target with
nothing platform-specific is fetched everywhere. A platform-bound one is
fetched where its platform is what the installing environment executes —
the host's own OS, or the image's inside a build container — and where a
dev.yml target consuming its pin's group builds for it: `dev up --target
snappy-server-linux64` and `dev build snappy-server-linux64` fetch
`SML-server-linux64` on any host, a `snappy-win64` build on a Linux build
host fetches `SML-win64` and `SML-server-win64` beside it, and `dev up`
with no `--target` fetches for every platform a declared target builds
for. Along a `depends_on:` edge a group is consumed where its exporter
builds: the `exports` of a `pak-tool-linux64` that `app-win64` builds on
are fetched for linux64, `app`'s own `deps` for win64
([Dependency targets](dev-yml.md#dependency-targets)). A target the
install leaves in the lock is noted once per pin, with the platforms its
group was fetched for; a script that wants one elsewhere names a
target that builds for it. A `steam` depot is one target decided by its
row ([Directives](#directives)).

`targets:` is the one way to name a variant: ficsit.app's own spellings
(`LinuxServer`, `Windows`) are the integration's, read nowhere in a
manifest. Nothing defaults a ficsit target: a bare row is every one.

### Carried workflows

A package that runs a process in its adopters — ai-flow's issue
commands, dev's plan and fleet jobs — ships the process's GitHub
workflow callers in its tree, under `workflows/` (a target's `/workflows`
files entry, [dev-yml.md](dev-yml.md#archive)). An adopter that runs the
process says so on the row that brings the package:

```ruby
group :build do
  gh "d3mlabs/ai-flow", "^1", assets: "ai-flow-*.zip", carries: :workflows
end
```

`dev deps update` then renders each file of the package's `workflows/` to
`.github/workflows/<file>`, at the version the lock pins, under a first
line naming the package, the version and the command that refreshes it:

```yaml
# carried from ai-flow 1.2.15 — do not hand-edit; run `dev deps update` to refresh
```

and prints each render: a missing copy is created, a copy behind the
render (another version, an edited body) is brought to it for review and
commit, a current one is left. The render is a copy of the package's
template: a fact of the repo is never edited into it — a workflow reads
the repo's facts as inputs or `vars.*`. A copy at the path without the
marker line is the repo's own: `dev deps update` leaves it alone and
reports it as such. Human review and merge stay the gate: the write lands
in the working tree, the diff is the repo's to commit.

The template is the package's tree in the store at the locked version,
so a `dev deps update` that locks a carrying row the store has not
installed yet installs it first, as it installs the interpreters.

The carry is the direct row's. A row without `carries:` renders nothing,
whatever its package ships; a dependency reached through another
package's manifest renders nothing: an adopter acknowledges the process
it runs. `carries:` names `:workflows` alone — anything else is refused
at load. A carrying row whose package ships no `workflows/` at the
locked version is refused when the lock is written, naming the target's
files entry; a carrying row whose integration places no tree in the store
(a `brew` formula, a `gem`) is refused the same way.

### Groups

Two groups are named by dev. **`project`** is the root group: an
ungrouped declaration lands in it, as does an `image` block. It holds the
project's own declarations — what the manifest exports when read as a
library — and the lock writes it as `group: project` on every such pin.
`group :project do … end` is the same group spelled out; its lines land
where ungrouped ones do. **`build`** is the toolchain group: what builds
the project rather than what it is made of. Every other group is the
project's own name for a purpose.

`ruby` and `python` are tools and go where their users are: ungrouped
when the project runs on them, inside a group when that group's gems or
pip pins are what needs them (`group :style do python "3.12"; pip
"clang-format", "18.1.8" end`). A group is what it declares: a target
consuming a group whose pip pins have no `python` in its closure, or
whose gems have no `ruby`, is refused at load naming where the lock's
interpreter is — declare it in that group, or name its group beside it
in `deps:` ([Edges between targets](dev-yml.md#edges-between-targets)).
The refusal reads the lock, so it leaves `dev deps update` served: edit
`dependencies.rb` and `dev.yml` together, relock, and the targets bind.
Grouped or not, the interpreters are never exports: a library does not
pick its consumer's Ruby. Nor are the gems and pip pins that install
under one: they go where their interpreter goes.

An image is neither: it is where a target runs, named by `environment:`,
and a target's closure never carries it. `dev up --target X` pulls the
image X is placed in and no other, whichever groups the closure names
([Installing for a target](#installing-for-a-target)).

A group's name says what the declarations are for; which targets consume
them is said in `dev.yml`, where a target names groups under `deps:` and
`exports:`. A group is **private** to a target that names it in `deps:`
alone, **public** when named in both, and **interface** when named in
`exports:` alone: never installed for that target, installed for a target
that depends on it. A group no target names installs only when the whole
lock does (`dev up` with no narrowing). The rule and the closure it
derives: [Edges between targets](dev-yml.md#edges-between-targets).

`exports:` reaches across the release boundary too. A release's
`release.json` records, per archive, the pins of the groups its build
exports — at their addresses, versions and locked targets ([One
build](lifecycle.md#one-build)) — and a `gh` row naming a
release dev cut admits them into the consumer's closure as `depends_on:`
admits a sibling target's exports: each exported pin lands in the
consumer's lock at exactly the version the upstream locked, minted from
the pin the release carries (its source, integrity and facts) rather
than asked of its channel — so a version the channel has since moved
past still locks — under the `gh` row's group, host and env
([gh](#gh-steam-cmake-ficsit-egs)). A cask crosses without a version,
Homebrew naming none: the consumer locks it by name, as it would its own
`cask: true` row. Each admitted pin records the row that admitted it
(`admitted_by: [gh:ai-flow]`), which is what keeps it through a
`dev deps update <other row>` and drops it when the row moves to a
release that no longer exports it, or leaves the manifest. A row the
consumer writes for the same package is the consumer's: it resolves as
any other.

### image

```ruby
image "snappy-linux", from: "ghcr.io/d3mlabs/unreal-engine-build-base:ue5.8-3" do
  apt "winbind", "dos2unix"               # OS packages on top of the floor
  persist true                            # keep one container per checkout
  volume "~/.dev/engines/ue:/ue"          # extra host:container mounts
  run_env "WWISE_TOKEN" => "wwise/token"  # credentials injected as -e, from dev cred
end
```

`from:` is the base image, resolved to its digest at lock time. `apt` lines
are the only OS packages a project declares. dev generates the Dockerfile
and the image's tag is the Dockerfile's SHA-256, so a changed floor or
package set is a lock diff and a new tag. `persist`, `volume` and
`run_env` do not enter the image; they describe how its container starts.
How the image is resolved, published and run: [Containers](containers.md).

The image's platform — its environment platform, the OS its containers
execute ([Two platforms](dev-yml.md#two-platforms)) — is read from the
base at `dev deps update`: the base's one
platform, or `linux/amd64` out of a manifest list, since dev's one Linux
platform is x86_64. It is a fact of the base, not the author: a manifest
list without `linux/amd64` is refused at `dev deps update` naming a base
that publishes it.

What the image can *build* is nothing it declares. A target placed in it
with the rows its build needs is the project's claim, proven by the
build: `cellbound-3d-win64` builds in the Linux image because the MSVC
toolchain row is in its block, not because the image lists `win64`.

The block also holds dependency rows and groups (`gh "ue", …`, `group
:build do … end`): they are installed in the image's environment — its
containers, and a host provisioned from it — and nowhere else
([Scoping a declaration](#scoping-a-declaration)).

### Placement catalog

The shapes a row takes in `dependencies.rb`, by where it is held and
what consumes it. A row inside an environment block is held in that
environment; a row outside every block is universal, held in each
environment where a target placed there names its group
([Scoping a declaration](#scoping-a-declaration)). The `dev.yml` side
of each shape — which target names the group, flat or per platform — is
the [Consumption catalog](dev-yml.md#consumption-catalog), which names
these shapes by letter. The two platform words the shapes use are
defined once, in [Two platforms](dev-yml.md#two-platforms).

**A. Universal row, one artifact.** Held everywhere a target that names
its group is placed.

```ruby
gh "cereal", github: "USCiLab/cereal", tag: "v1.3.2"
```

**B. Universal row, per-platform published targets.** The lock holds
every target the dependency publishes; each environment fetches the one
its platform executes, and a consuming target's platform selects
([Dependency targets](#dependency-targets)).

```ruby
ficsit "SML", version: "^3.12.0"
```

**C. Narrowed.** The row locks the targets it names and no other.

```ruby
ficsit "SML", version: "^3.12.0", targets: ["SML-server-linux64"]
```

**D. Rows one image needs.** The image's own packages and the toolchain
only its builds use, inside its block.

```ruby
image "app-linux", from: "ghcr.io/o/base:1" do
  apt "lib32gcc-s1", "lib32stdc++6"
  group :build do
    gh "MsvcWine", github: "o/toolchains", tag: "t2", assets: "msvc-wine-linux-x86_64.tar.zst.*"
  end
end
```

**E. Rows one host OS needs.** The Mac editor and the Xcode a Mac's
`dev up` installs and a Linux runner's never does.

```ruby
host :darwin do
  group :editor do
    gh "UnrealEngineMac", github: "o/ue", tag: "5.8-mac-1", assets: "UE-Editor-Mac.tar.zst.*"
    xcode "26.1.1"
  end
end
```

**F. One group across environments.** One group name is one purpose;
each environment supplies its half, and a target naming `build` gets
the half its environment holds plus the universal half. The universal
half may equally be written inside each block — one pin either way.

```ruby
group :build do brew "zstd" end
image "app-linux", from: "…" do group :build do gh "MsvcWine", … end end
host :darwin do group :build do xcode "26.1.1" end end
```

**G. Same row in some environments, not all.** Write it in each block.
The rows must ask for the same thing — the same requirement, the same
keywords — and lock as one pin held in each; `dev deps update` refuses
a difference naming the pin and both asks.

```ruby
image "app-linux", from: "…" do gh "DepotDownloader", github: "SteamRE/DepotDownloader", tag: "3.4.0", assets: "DepotDownloader-{os}-{arch}.zip" end
host :darwin do gh "DepotDownloader", github: "SteamRE/DepotDownloader", tag: "3.4.0", assets: "DepotDownloader-{os}-{arch}.zip" end
```

**H. A dependency the publisher split per target platform.** Two
forms. In one cross environment, two groups inside its block, and the
consuming target's platform block picks ([Consumption
catalog](dev-yml.md#consumption-catalog), shape 5):

```ruby
image "app-linux", from: "…" do
  group :sdk_win   do gh "VendorSDK-Win",   github: "vendor/sdk-win",   tag: "4.2", assets: "sdk-win64.zip" end
  group :sdk_linux do gh "VendorSDK-Linux", github: "vendor/sdk-linux", tag: "4.2", assets: "sdk-linux64.tar.gz" end
end
```

With one environment per platform, one group name in each block, and
the environment picks (shape 4):

```ruby
image "app-win",   from: "…" do group :sdk do gh "VendorSDK-Win",   github: "vendor/sdk-win",   tag: "4.2", assets: "sdk-win64.zip" end end
image "app-linux", from: "…" do group :sdk do gh "VendorSDK-Linux", github: "vendor/sdk-linux", tag: "4.2", assets: "sdk-linux64.tar.gz" end end
```

**I. A peer.** A row whose runtime presence the target's consumers
provide: a universal row in a group the target exports and does not
bundle. Snappy's SML is two dependencies because the publisher packaged
two things — the source tree the mod compiles against (`gh "SML"` in
`:build`, PRIVATE) and the built mod the game loads (`ficsit "SML"` in
`:runtime`, exported).

```ruby
group :build   do gh "SML", github: "satisfactorymodding/SatisfactoryModLoader", tag: "v3.12.1" end
group :runtime do ficsit "SML", version: "^3.12.0" end
```

**J. Tooling no target consumes.** A universal row in a group no
`deps:` names; a bare `dev up` installs it, and `dev up --target` never
does.

```ruby
group :dev do gh "d3mlabs/ai-flow", "^1", assets: "ai-flow-*.zip" end
```

**K. A library's manifest.** Its ungrouped rows (`group :project`) are
what its recipe target exports ([Groups](#groups)); a consumer's lock
receives them through one `gh` row on the release, and the consumer's
environments place them (shape 13).

**L. A library dev carries.** An integration's tooling is a group of
dev's own manifest, owned by a target that ships nothing
(`xcode-integration: { packager: none, deps: [xcode] }`), pinned in dev's
lock. A consumer's lock receives the pin through the integration it
uses — no row for it, no release boundary; the dev install is the
carrier — and the consumer's using declaration places it (shape 13).
See [Integration tooling](#integration-tooling).

```ruby
# dev's own dependencies.rb
host :darwin do
  group :xcode do
    brew "xcodes"
  end
end
```

### Integration tooling

An integration that needs a tool of its own (`xcode` needs `xcodes`,
`wwise` needs `wwise-cli`) declares it in dev's own `dependencies.rb`,
under a group of the integration's name owned by an `<integration>-integration`
target of dev's `dev.yml`, and dev's own lock pins it. When your project
uses the integration, `dev deps update` copies that pin into your lock as
an ordinary pin admitted by the integration (`needed_by: [xcode]` in the
lock), at the version dev locked — your
`dev deps update` moves it only when the dev you run moved its own lock
— and `dev deps install` installs it first. Declaring the same tool
yourself takes the version over: your row resolves as any other, and the
pin keeps its admission.

### Custom integrations

```ruby
require_relative "lib/my_integration"

Dev::Deps.define do
  register :my_type, MyIntegration

  my_type "some_dep", ">= 1.0"
end
```

An integration implements `Dev::Deps::Integration` (`install_all(pins,
root:)`) and `Dev::Deps::Repository` (`find(id)`), and registers a
`Dev::Deps::VersionScheme` saying how its versions order.
A `dependencies.rb` beside the class file declares the integration's own
tooling. Design notes: [deps-architecture.md](deps-architecture.md).

## The lock

`deps.lock` is one YAML file pinning every dependency in every group to an
exact version plus integrity facts, nested by integration. `dev deps
update` writes it; commit it; never edit it by hand.

A lock records what a dependency publishes, not the machine that wrote it
and nothing about the manifest it was resolved from: whether it still
answers `dependencies.rb` is checked at every command start, never stored.
A pin with one published file carries that file's hash; a pin with several
published variants carries a block of them, one entry with a `hash` each.
A pin also carries its `source`: the fully qualified reference its service
installs exactly this version from (a commit, a digest, `tap@commit`,
`name==version`), which is what lets a host converge to the pin rather
than to its own index. The same `dev deps update` on a Mac and a Linux box
writes the same bytes.

A dependency's variants are its **targets**, named in the grammar dev.yml's
own targets use — `<dependency>[-<role>][-<platform>]` — under a `targets:`
block: every target the version publishes, or the ones the declaring rows
name ([Dependency targets](#dependency-targets)). A ficsit mod declared
bare locks its three, the client and the two dedicated servers:

```yaml
ficsit:
  SML:
    group: project
    version: 3.12.1
    targets:
      SML-win64:          { hash: SHA256=… }
      SML-server-win64:   { hash: SHA256=… }
      SML-server-linux64: { hash: SHA256=… }
```

A target's entry is identity and integrity: the hash alone. Where the
bytes are is asked of the forge when they are wanted — `dev up` asks
ficsit.app for the download of `(mod_id, version, target)` and verifies
the answer against the hash, as the `gh` integration runs `gh release
download` against the pin's repo and tag — so a forge that moves its
downloads changes nothing in the lock. A cached target asks nothing. A
ficsit pin written before dev#835 carries a `link` beside each hash; it
is not read, and the next `dev deps update` drops it.

The forge's own spelling of each variant (ficsit.app's `Windows`,
`WindowsServer`, `LinuxServer`; steamcmd's `linux`) is the integration's
to map and appears nowhere outside it, so a script, a `dev deps path`
operand and a dev.yml target all speak one grammar. A steam pin's one depot
is one target with no facts beside its name (`SatisfactoryServer-linux64:
{}` — Steam publishes no hash; `steamcmd … validate` is the integrity
check). A gh release's assets need
no table: those of a dev-released upstream are target names already, and a
foreign release's `assets:` glob with `{os}`/`{arch}` is its mapping. A
publisher whose variants are not dev targets — brew's bottle tags
(`arm64_tahoe`, `x86_64_linux`) — keeps a `platforms:` block keyed by its
own names.

An `image` pin carries the floor's tag and digest, the platforms the floor
publishes and the one the image is (`platform:`, read from the floor),
the sorted `apt` set, and the generated Dockerfile's digest. A dev that computes a different digest for the lock
on disk refuses to run and names `dev deps update`.

A pin declared inside environment blocks carries where it is held, under
`environments:` — the hosts by OS and the images by name, sorted:

```yaml
environments:
  host: [darwin]
  image: [snappy-linux]
```

A pin with no `environments:` is held everywhere: one of its rows is
outside every block, or the lock predates the key. An install keeps the
pins its own environment holds — the host's OS, or the image a container
or provisioned host came from.

Each platform word in the lock is one of the two platforms defined in
[Two platforms](dev-yml.md#two-platforms). Target platform: a
dependency's `targets:` block, keyed in dev's target grammar
(`SML-server-linux64`), and a dev.yml target's `platforms:` (`win64`,
`linux64`, `macos`). Environment platform: an image pin's `platform:`,
in docker's spelling (`linux/amd64`), and the OS under `environments:
host:`. A brew pin's `platforms:` block is neither: it is keyed by the
publisher's bottle names (`arm64_tahoe`, `x86_64_linux`).

## Commands

### `dev deps update [<declaration>…]`

Resolves `dependencies.rb` and writes `deps.lock`. Bare, it is `bundle
lock --update`: after `brew update`, every pin moves to the newest version
its declaration admits, so the lock is today's for every channel at once.
Naming declarations is `bundle update <gem>`: the named declarations and
what their integrations need re-resolve, and every other pin stays as the
lock has it — whatever its declaration now says. A pin whose declaration
changed and was not named is not moved; `dev deps check` and every
command's guard report it as no longer answering `dependencies.rb` until
it is named or the bare verb runs. A named declaration may be one the
lock does not hold yet: a gem just added to `dependencies.rb` is locked
by name, and every other pin stays. A name `dependencies.rb` does not
declare is refused, naming the declarations it has. A pin no declaration
asks for any more is dropped by either verb.

The verb writes `deps.lock` and, when gems are declared, the files
bundler's solve goes through: `Gemfile` and `Gemfile.lock`
([gem](#gem)), and in [gem mode](#gem-mode) the gemspec's `# dev:`
regions. Undoing a run you did not mean to keep restores all of them,
not `deps.lock` alone; dev ships that rule as the `deps-update-outputs`
skill (`share/cursor-skills/deps-update-outputs/`), linked machine-wide
with dev's other skills ([agents.md](agents.md#skills)).

A pin that re-resolves to the version, hash and facts the lock already
has keeps the lock's `source` and `tap_commit`, so an update that moves
nothing changes no line. A steam pin never has a `source` (SteamCMD
installs a branch tip and publishes no way to install a past build), so
`dev deps check` names it as re-resolved on every update.

The output names every pin added, moved or dropped, and a named
declaration whose pin is already what its rule chooses as `unchanged` —
silence would read as ignored. A move on a channel
that keeps series heads says which rule chose the version — `series head
v1 → 1.3.0` (the version as the repo's tags spell it), or `greatest
satisfying` where the ask stopped short of the heads — and which releases
the heads passed over ([Series heads](#series-heads)); on a channel with
no heads there is one rule and nothing to say. It also warns per brew
formula the image build would compile from source because its tap ships
no `x86_64_linux` bottle. When `brew update` fails (offline, a prefix this
user cannot write) the update warns and resolves against the index brew
has. A repository that cannot answer (a registry refusing this host's
token, a network down) fails the update and leaves `deps.lock` as it was.

### Series heads

A channel whose store keeps a movable pointer per series — a gh repo's
`v1`, `v2` tags, moved by `dev deploy gh` ([lifecycle.md](lifecycle.md#gh))
— has a **head** per series: the release the pointer names. On such a
channel **a range resolves among the deployed releases**: a release is
available to a range when its series has a head and it is at or before
that head; a release past its head, or of a series that keeps no pointer,
is not. The greatest available release satisfying the range is the pin,
whatever the range's spelling — `^1`, `>=1 <2`, `>=1`, `^1.2`,
`>=1.2 <2` all read the same pointer — so the lock reads what an
adopter's `uses: …@v1` resolves through. Rolling a deploy back
(`dev deploy gh --release 1.3.0` while 1.4.0 is cut) moves `v1`, and the
next `dev deps update` locks 1.3.0 again; nothing re-locks the version
the operator just rolled away from. A release cut and not yet deployed is
reachable by name only.

`tag:` and `sha:` are exact and never gated: an exact ask names a
release, deployed or not. A repo with no series tags at all keeps no
heads, and a range there resolves to the greatest satisfying version.

A range that only undeployed releases satisfy is refused, naming them,
the head, and the spelling that names one:

```
dev: ai-flow `>=1.4 <2`: 1.4.0 is cut past v1 → 1.3.0 — a range resolves among deployed releases; name it (tag: "1.4.0") or wait for its deploy
```

`dev deps update` says which rule chose each moved pin — the series head
the pick is, or the greatest available release beside heads the range
stopped short of — and names the releases the heads passed over:

```
dev: moved ai-flow 1.4.0 → 1.3.0 (series head v1 → 1.3.0; 1.4.0 cut, not deployed)
dev: added ai-flow-pinned 1.4.0 (greatest satisfying)
```

A series tag stays a version of the universe too — `tag: "v1"` names it
exactly, as it always did. It is read as a pointer only when a release
of its major sits at its commit; a `v<major>` tag at any other commit is
a version like any tag and names no head.

### `dev deps install [--group G]… [--except G]… [--integration I]… [--target T]… [--pinned-taps]`

Installs the lock on this machine, filtered to the detected env and host.
`--group` keeps only the named groups; `--except` drops them and wins;
`--integration` keeps only the named lock keys (`brew`, `gh`, `bundler`,
…); `--target` keeps what the named targets demand ([Installing for a
target](#installing-for-a-target)). Interpreters are pins like any
other, so an image bootstrap's `--group build --integration brew` never
installs the project Ruby. `--pinned-taps` installs brew formulae from
taps checked out at the lock's commits; image builds use it by default.

Finishes by refreshing agent skill links ([Agents](agents.md)).

### Installing for a target

`--target <t>` narrows an install to what a declared target asks of the
lock: the groups its dependency closure names — its own `deps:`, and
along every `depends_on:` edge the dependency's `deps:` and `exports:`
([Edges between targets](dev-yml.md#edges-between-targets)) — and the
image its build is placed in, whatever group that image's block put it
in. The image enters that way only: a group in the closure never
carries the image pinned in it, so a host-placed check naming the root
group for its Python pulls no container. Within a pin that locks several
targets, the ask also says which are fetched: the ones for the platform
the target builds for, and for the platforms of the targets it builds on
([Dependency targets](#dependency-targets)). Repeat the flag and the asks
join: `dev up --target snappy-tests
--target snappy-format` installs the union. A name is read as the verbs
read one — `snappy-editor` admits every build of the declaration, so its
ask is all of theirs; a name that spells no target is refused as `dev
build` would refuse it. Named alone, `--target` installs only what the
targets demand; with `--group` beside it, both; `--except` still wins.

The same install runs inside the working verbs: `dev build X`, and `dev
run X` and `dev package X` through it, install closure(X) where the
build is placed before anything else runs
([`dev build`](lifecycle.md#dev-build)), so a fresh box's first `dev
build` pulls the toolchain it is about to use and nothing else. A
project without `targets:` refuses the flag; a lock unreadable against
dev.yml leaves the graph unbound and refuses it naming `dev deps
update`.

Where the pins of those groups land is containment, not the ask: an
install places the pins its own environment holds — the rows written
inside that environment's block, and the universal rows outside every
block ([Scoping a declaration](#scoping-a-declaration)) — so `dev up
--target cellbound-3d-editor-macos` on a Mac installs the `host :darwin`
block's editor rows and the universal ones, and the same ask restated
to the Linux image's container installs the image's. A group a target's
`deps:` names that no environment the target lands in holds is refused
when dev.yml loads ([Edges between
targets](dev-yml.md#edges-between-targets)).

### `dev up`

Converges the host layer ([Configuration](configuration.md#host-tooling)),
installs the lock, brings the build container up if the lock pins an image
([Containers](containers.md)), then runs the project's `up:` command.
Outside a project it converges the host layer only. `--no-cache` runs the
project half from an empty data root ([Containers](containers.md#the-cold-run)).

`dev up` takes `dev deps install`'s narrowing flags, and the one ask
reaches both halves. An `image` block is a pin in the root group
(`project`), so a selection that leaves its group out — `dev up --except
project` on a library whose ungrouped declarations are its consumers'
pins — pulls no image and starts no container; the line `dev: <image>
left down — outside this up's selection (--except project)` says so. A
selection that keeps the image is what the container's own `dev deps
install` is run with: `dev up --except integration` on a Mac leaves the
Steam depot out inside as well as outside. `dev up --target X` keeps the
image X's build is placed in by identity, whatever its group — and no
image X is not placed in, whatever groups its closure names — and is
restated to the container as `--target X`: the container resolves the
target against the same dev.yml and lock ([Installing for a
target](#installing-for-a-target)). In a workflow, `d3mlabs/dev/up`
takes the same words through `args:` (`args: --target snappy-tests`).

### `dev deps check`

Exits non-zero when `dependencies.rb` and `deps.lock` disagree, or when
`deps.lock` differs from what this machine last installed. The same checks
run at every command start. It also names each pin the lock cannot keep
across updates (a steam branch tip), so a lock that moves on every
`dev deps update` is no surprise.

### `dev deps path <target>`

Prints a locked target's absolute path: `dev deps path UnrealEngineMac`,
`dev deps path xcode`, `dev deps path SML-server-linux64`, `dev deps path
Wwise`. Scripts use this instead of reconstructing the store layout. The
operand is a target in dev's target grammar
(`<dependency>[-<role>][-<platform>]`), looked up across the lock's pins
under the one-value rule `dev build` follows: a name admitting one target
answers it, and a partial name admitting several is refused naming them
(`dev deps path SML` over a mod locking three targets: `'SML' admits 3
targets: SML-win64, SML-server-win64, SML-server-linux64 — name one`). A
dependency with one universal artifact (Xcode, a gh source tree, a steam
depot, a wwise cache) has one target named by the dependency. A script
that needs the target for its own platform writes `dev deps path
DepotDownloader-$DEV_PLATFORM`. A target the install left in the lock is
refused naming the install that fetches it: where its platform executes,
or for a dev.yml target that builds for it (`dev up --target <target>`;
[Dependency targets](#dependency-targets)).

Two pins may publish one target name — snappy's gh `SML` (the source
tree) beside its ficsit `SML` (the zips). The bare name is refused listing
each with its integration, and the integration qualifies it: `dev deps
path ficsit SML-win64`, `dev deps path gh SML`. The qualifier is needed
only then; the pins `dev deps path` answers are `ficsit`, `xcode`, `gh`,
`steam`, `egs` and `wwise`.

A `gh` tree keyed by platform (`assets:` with `{os}`/`{arch}`) answers the
tree of the platform the command runs on: a Mac and its container each get
their own.

A pin held in other environments alone ([Scoping a
declaration](#scoping-a-declaration)) is in their data roots, and no
`dev up` here would place it: the refusal names them and the
environment the command runs in — `` SML@v3.12.1 lives in `image
"satisfactory-mod-base-linux"`'s data root, not `host :darwin`'s — ask
for it from inside: a command placed there `` — rather than an install.
The environment is the image this machine was provisioned from, else the
host of its OS; the same resolution the install filters the lock by.

## What `dev up` does per directive

### ruby

Installs the locked Ruby as a brew bottle, creates the project's gem home
under the data root, and writes two files at the repo root:

- `.shadowenv.d/510_ruby.lisp` — puts the Ruby on `PATH` and sets
  `GEM_HOME` to the project's gem home,
  `<data root>/gems/<name>/<host|container>/<keg version>`, where `<name>`
  is dev.yml's `name`. `GEM_PATH` is that gem home followed by the keg's
  own gem directory, so the Ruby's default gems stay loadable.
  Machine-specific; gitignored ([the list](gitignore.md)).
- `.ruby-version` — the bare version string, for tools that are not
  shadowenv-aware (RubyMine, Bundler's `ruby file:`, setup-ruby). **Commit
  it.** `dev up` rewrites it from the lock every run, so edit
  `dependencies.rb` to change the Ruby, not this file.

Two projects locking two patches each run their own; the kegs coexist. Two
projects locking one patch share the keg and nothing else: each has its own
gem home, so `bundle install` in one never touches the other and `bundle
clean` reclaims only its own. The gem home is the user's, not the brew
prefix owner's, so a user who does not own the prefix installs gems without
writing the keg. A project that declares no `ruby` runs its commands under
whatever Ruby the shell has.

Once everything installed, the install probes each interpreter it covered
through the project activation (`shadowenv exec`): where `ruby` (or
`python3`) resolves and the version it reports. An interpreter resolving
to another version than the lock's — or to nothing — fails the install
after the files are written, naming the pin, the version and path found,
and the `.shadowenv.d` file whose prepend put that directory ahead of the
pin's (or that no file did and the shell's own PATH supplied it). The
manifest refuses the one known cause at load ([Declaring](#declaring):
a `brew` row for a pinned interpreter); this catches the symptom whatever
the cause, so a green `dev up` means the pinned interpreter is the one
that runs.

### python

Installs the locked Python through brew, builds the project venv on that
keg under the data root, and links it as `.venv` at the repo root
(`.venv-container` inside the build container). Both links are gitignored
([the list](gitignore.md)). The venv's `VIRTUAL_ENV` and `bin` enter the
project environment. `pip` declarations install into it.

### gem

Writes `Gemfile` and `Gemfile.lock` from the declarations and runs `bundle
install` — on the host against the host Ruby, and again inside the build
container against the container's. `Gemfile.lock` carries bundler's
`CHECKSUMS` section (`bundle lock --add-checksums`); a bundler older than
2.5 is refused by name. A project with a gem target writes its Gemfile in
[gem mode](#gem-mode).

## Gem mode

A project that ships a gem has a target with `packager: rubygem`
([dev-yml.md — rubygem](dev-yml.md#rubygem)). Nothing in
`dependencies.rb` says so: the target is the trigger, and the project's
one `Gemfile` reads as a gem's. `dev deps update` then writes three
files, each from the two manifests:

**The gemspec** is `<root>/<name>.gemspec` — `rspock.gemspec` at the
project root for a one-gem repository, `gems/b/b.gemspec` for a
rails-style second gem. Two regions in it are dev's and are rewritten on
every update:

- `# dev:dependencies` … `# dev:end` — one `add_dependency` per `gem` row
  in the target's groups (its `deps:` and, along `depends_on:`, what the
  dependencies export), with the requirement as `dependencies.rb` states
  it. The gemspec states the range; the lock states the point.
- `# dev:files` … `# dev:end` — the target's `files:` selection, restated
  as fnmatch rules and evaluated over the gem's root when the gemspec
  loads. A file added under `lib/` ships without a relock; `gem build`
  over a release's stage (the checkout's tracked files) packs what the
  stage holds and nothing the working tree merely has.

Everything outside the regions is the author's. A gemspec that does not
exist is written whole: the regions, `version` read from the project's
one `VERSION` (`../VERSION` per level of nesting — `dev release` bumps
`VERSION` and the lock's `PATH` entries together, nested ones included),
`require_paths`, `bindir`/`executables` over `exe/`, and the identity
lines seeded from the repository — `authors`/`email` from git config,
`homepage` and `source_code_uri` from `origin`, `license` from a
`LICENSE` file whose head names MIT or Apache-2.0, `required_ruby_version`
at the Ruby pin's major.minor as a floor. Those are written once and
never touched again; widen or correct them freely. A gemspec on disk
without both marker pairs is refused naming the file and the markers to
add (see the recipe below).

**The Gemfile** holds, per gem target, `gem "<name>", path: "<root>"`
inside `group :<target> do … end`, so the gem and its runtime
dependencies select as the target's group (`BUNDLE_WITHOUT=rspock` leaves
both out). The rows the gemspec declares are not repeated; the other
groups follow as in any project. No `ruby` directive is written:
`required_ruby_version` is the gemspec's contract. Two gems at the root
share one `PATH remote: .` block in the lock; a nested gem gets its own
`remote: gems/b`.

**The lock.** `bundle lock --add-checksums` runs after the gemspecs are
written, since the Gemfile's gem line reads them. Updating a gem the
Gemfile leaves to a gemspec (`dev deps update zeitwerk`) moves bundler's
whole set, because bundler unlocks by Gemfile name.

A gemspec whose regions no longer match what an update would write is
drift, reported at every command start like a lock behind its manifest
(`rspock.gemspec: the dev regions are out of step with dependencies.rb
and dev.yml — run dev deps update`). Edits outside the regions are not.

### Adopting an existing gem repository

For a repository that already has a hand-written gemspec and Gemfile:

1. On the gem's target in `dev.yml`: `packager: { rubygem: { files:
   [lib, exe, LICENSE, README.md], name: <gem name if not the target's> }
   }`; `root:` for a gem not at the project root; `deps: [runtime,
   project]` — the gem's group and the group holding the Ruby pin, since
   bundler rows install under a Ruby and the target must reach it (`dev
   up` refuses one that does not, naming the two ways to).
2. In the gemspec, put `# dev:dependencies` / `# dev:end` around the
   `add_dependency` lines and `# dev:files` / `# dev:end` around `files =`.
   Keep `version`, `authors` and the rest as they are.
3. Move the dev and test gems from the hand Gemfile into
   `dependencies.rb` groups the check targets consume (`group :test do
   gem "minitest" end`, `deps: [test]` on the target that runs them); the
   runtime gems into the gem target's own group (`runtime` above). A
   target name takes no underscore: a gem named `ast_transform` is a
   target `ast-transform` with `name: ast_transform`.
4. Delete the hand Gemfile. `dev deps update`.
5. Commit `Gemfile`, `Gemfile.lock`, `deps.lock` and the gemspec.

### brew

Installs each formula at its locked version and verifies a matching keg
exists afterwards; a mismatch fails with `VersionMismatchError`. If the
installed version differs from the lock, dev installs the locked version
from the formula's tap at the commit the lock recorded. Casks are not
verified.

The project runs the locked keg, not whatever brew has linked: `dev up`
writes `.shadowenv.d/515_brew.lisp` putting each locked formula's `bin`
first on `PATH`, so two checkouts can use two versions of one formula. dev
also adds locked formulae to `HOMEBREW_NO_CLEANUP_FORMULAE` so your `brew
cleanup` never removes a keg a lock names.

If the lock is stale — the formula at the locked commit no longer installs
— the error says so; run `dev deps update`. Design notes:
[ADR-0003](DECISIONS.md#adr-0003--a-brew-lock-has-bite-on-both-sides),
[ADR-0005](DECISIONS.md#adr-0005--a-taps-commit-moves-only-when-its-pins-move).

### xcode

Installs `/Applications/Xcode-<version>.app` through `xcodes` and publishes
`DEVELOPER_DIR` into the project environment. Interactive runs pass Apple
ID, 2FA and sudo prompts through to you; headless runs fail with the
remediation. Pre-install once by hand on a CI runner.

### wwise

Downloads the SDK and Unreal integration into `~/.dev/wwise/<sdk>/` with
`wwise-cli`, laid out as its cache so a container can mount it read-only
and run `wwise-cli integrate-ue --offline`. The Audiokinetic login comes
from `dev cred` as `wwise/email` and `wwise/password`
(`WWISE_EMAIL` / `WWISE_PASSWORD` in the environment first), read only when
the locked version is not yet downloaded.

### gh, steam, cmake, ficsit, egs

Downloaded or checked out into version-keyed trees under the data root;
see [Data root](data-root.md). Projects reach them through `dev deps path`
or, for `cmake`, the `build/_deps/<name>-src` link `dev up` maintains. A
`gh` tree that ships a `bin/` is also put on the project `PATH` through
`.shadowenv.d/515_gh.lisp`.

A `gh` row of a release dev cut — one carrying a `release.json` asset —
brings the release's exported pins with it. `dev deps update` reads the
asset for the one release the row resolves to (the listing that
enumerates the repo's releases is not re-read per version; the asset is,
once, on the pick) and queues each exported pin as a declaration: the
package at the address the upstream read it from, at exactly the version
it locked, resolved from its own channel under the row's scope. The
consumer's lock then carries the upstream's pin beside the `gh` pin —
a ficsit mod the upstream's recipe depends on, a `gh` tree it runs
beside — and installs it as any pin of that channel. A pin exported with
targets is locked for every target it publishes, as a row naming none
is; install selects by platform ([Dependency
targets](#dependency-targets)). A release without the asset — an
upstream not released by dev — exports nothing, as before: the row is
the one pin.

#### Self-contained trees

A target that ships its manifest and lock — `dependencies.rb` and
`deps.lock` in the released tree — is installed **self-contained**: dev
converges the tree's dependencies into the tree and writes one
`bin/<name>` launcher per `exe/<name>`; the tree exports nothing. A
target that ships neither is a plain asset: dev downloads and extracts
it, and a `bin/` it carries goes on the project `PATH` as above.

Self-contained means nothing of the caller's project — no gems, no lisp,
no environment — is needed to run the tree's executables, and nothing of
the tree enters the project's lock, gem home or environment; the
consumer records one pin and gets the tree's `bin/` on `PATH`. A
toolchain keg the tree's lock pins is the one thing shared, and brew owns
it, host-level, as for every project.

The property is of the tree's content, decided per target by what its
`files:` ship, not of the project that releases it. dev's own targets
and the one it is written for:

| target | ships `dependencies.rb` + `deps.lock` | installed as |
|---|---|---|
| ai-flow | yes | self-contained: its pinned Ruby through brew, its gems vendored into the tree, a launcher per `exe/` |
| `dev-core` | no — the manifest and locks stay out by design | a plain tree; the `dev-core` formula owns its runtime, so the tree is framework-dependent |
| `dev` (the d3mlabs deployment) | no — it ships no program, only `config.yml` and the `Brewfile` | a plain asset the `dev` formula installs by name |

Converging the dependencies is each ecosystem's work. For a Ruby tree —
the one ecosystem today — it is the gem integration's steps, in bundler's
words. Before the tree publishes, `dev up` reads the tree's lock, installs
the Ruby it **pins** through brew, runs a frozen `bundle install` so the
gems are **vendored** into the tree's own `vendor/bundle` under that
keg's bundler, and writes a **binstub**-shaped launcher per executable.
The vendored gems live and are collected with the tree; no project gem
home is touched. Only the Gemfile's runtime groups are vendored
(`BUNDLE_WITHOUT=development:test`): the installed tree is a deployed
tool, and its `development` and `test` groups are the producer's checkout
tooling, never run from the tree.

The launcher is `bin/dev`'s sh half and nothing more: it unsets the
harness activation (`RUBYOPT`, `RUBYLIB`, `BUNDLE_*`, `BUNDLER_*` — the
same list `bin/dev` unsets) and execs the keg's Ruby on `exe/<name>`. It
exports nothing, and `GEM_HOME`/`GEM_PATH` pass through untouched: they
are the caller's gem environment, and the tool's children (a `dev` it runs
in a checkout, an agent's `bundle exec`) inherit them as they would from
any other process.

Selecting the tree's gems is the executable's job, in-process, the way
`bin/dev` selects dev's own. Bundler lays the vendored gems under
`vendor/bundle/ruby/<ruby_version>` — a gem home — so an `exe/<name>`
finds them by position relative to `__dir__` and puts them in front of
the Ruby's own bundled gems, nothing from the environment:

```ruby
tree = File.expand_path("..", __dir__)
tree_gems = File.join(tree, "vendor/bundle/ruby", RbConfig::CONFIG["ruby_version"])
ruby_own_gems = File.join(RbConfig::CONFIG["rubylibprefix"], "gems", RbConfig::CONFIG["ruby_version"])
Gem.use_paths(tree_gems, [tree_gems, ruby_own_gems])
```

`Gem.use_paths` touches no `ENV`, so the executable's gem selection is
invisible to its children. With the launcher's unset in front of it, the
tool works the same from any project — or from no project — under any
caller's activation.

The release side has the same shape. A target with `packager: { archive:
{ vendor: true } }` vendors the bundle into the stage before archiving
it, so the asset ships the gems; installing such a tree asks brew for the
Ruby and writes the launchers only. Vendoring binds the asset to a
platform when any gem compiles a native extension — pure-Ruby tools ship
one asset for every machine.

A gh tree is keyed by its version alone, so the converged tree is the
first installing machine's: a tree is per data root, and a data root is
per machine or per side of a build container.

Whether a tree is **complete** for that install — the lock beside the
manifest, a Ruby pinned for the executables and gems to run under, an
`exe/` to write launchers for, no `bin/<name>` an `exe/<name>`'s launcher
would overwrite — is checked where the producer can fix it: the `gh`
channel refuses an incomplete tree at `dev package`, before the release
is cut and immutable ([`dev package`](lifecycle.md#dev-package)). The
install's own refusals on the host stay as the last line of defence.

A steam pin is the branch's build id at lock time, with no `source`:
SteamCMD's `app_update` installs the branch tip, and its `download_depot`
writes one depot's files without the app manifest and refuses large
depots, so no past build is installable by reference. `dev deps update`
re-resolves it every time, and `dev deps check` says so.

## What the checkout carries

Committed: `dependencies.rb`, `deps.lock`, `.ruby-version`, the
generated `Gemfile` / `Gemfile.lock` when gems are declared, and a gem
target's gemspec ([Gem mode](#gem-mode)). Gitignored:
the activation state `dev up` writes for this machine. The full list, with
the command that writes the ignore lines:
[What dev writes into a checkout](gitignore.md).
