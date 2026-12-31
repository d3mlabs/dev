# dev.yml reference

`dev.yml` sits at the git root and declares the project's name, its
commands, and — for projects that ship something — its build targets,
deploy channels and release contents.

```yaml
name: myproject

engine:                 # optional: minimum container engine size
  cpus: 8
  memory_gib: 24

commands:
  up:
    desc: Setup dev environment
    run: ./bin/setup.rb
    environment: host
  build:
    desc: Build the project
    run: ./bin/build.sh
    environment: myproject-linux
  test:
    desc: Run tests
    run: ./bin/test.sh
  console:
    desc: Start Ruby console
    run: ./bin/console
    repl: true
  db:
    desc: Database chores
    commands:
      reset:
        desc: Reset the dev database
        run: ./bin/db_reset.sh
```

## The model

A project is a `dev.yml` beside a `dependencies.rb`. The manifest
declares the dependencies and sorts them into **groups**; `dev.yml`
declares the **targets**; a target is what relates the two. A target
names:

- `deps:` — the groups installed before it is built or run;
- `exports:` — the groups a target that depends on it gets along with it;
- `depends_on:` — the targets built before it, whose `exports:` it inherits;
- `carries:` — the targets whose `exports:` its archive carries as data for
  the tool installed from it, without building on them;
- `environment:` — the image, or the host, its build and run are placed in.

An image is a dependency like any other: an `image` block in the
manifest, a pin in the lock, named here by a target or a command as the
place its body runs. How an image is built, pulled and kept is in
[Containers](containers.md).

A dependency publishes **targets** too, named in the grammar the
project's own targets follow (`SML-win64`, `SML-server-linux64`). The
lock holds every one; a target's platform decides which of them its
build installs, and a script names one with `dev deps path <target>`
([Dependency targets](#dependency-targets)). The platform a target is
*for* and the platform its environment *is* are two different facts,
defined in [Two platforms](#two-platforms); the shapes a declaration
takes across them are the [Consumption catalog](#consumption-catalog).

A **command** is shell: a `commands:` entry runs a script in an
environment and knows nothing of groups or targets. Two commands may
instead bind to a target: `test` and `style` with `target:` are
**checks**, and `dev test` is `dev run <target>` — the target's closure
installed, its edges built, its `run:` executed where the target is
placed ([Checks that run a target](#checks-that-run-a-target)).

The rest of this page is the reference. Every key table carries the key's
type, whether it is required, its default when omitted, and what it
conflicts with or requires. A one-of value is spelled `a | b`; a nested
map has its own section and table.

## Top-level keys

| key | type | required | default | meaning |
|---|---|---|---|---|
| `name` | string | yes | — | Display name, and the key dev stores the project's artifacts under. |
| `engine` | map, see [engine](#engine) | no | none | The smallest container engine this project's builds were tuned for. dev sizes the engine up to it and refuses to run a containerized command on a smaller one. See [Containers](containers.md#engine-resources). |
| `commands` | map of name → [command](#commands) | no | none | The project's commands. |
| `targets` | map of name → [target](#targets) | no | none | What the project builds. Declaring any makes `dev build` and `dev package` exist. |
| `runner_roles` | map of name → [role](#runner-roles) | no | none | Roles `dev runner register --role <name>` enrolls for this repo (and `--role owner/repo:<name>` from any directory): a declaration (`<name>: { labels: [...] }`, plus `group:` and `workflows:` for an org role and `confined: true` for a work step that runs as a separate identity) or a reference to another project's declaration (`<name>: { from: owner/repo }`). See [Runners](runners.md#roles). |
| `agent` | map, see [agent](#agent) | no | none | The project's policy for agents dev runs in this checkout (`dev agent run --cwd`, `dev plan split`, `dev plan build-node`): a model per verb, and the MCP servers the agent may be handed. See [Agents](agents.md#dev-agent-run). |
| `coverage` | `false` or map, see [coverage](#coverage) | no | one report at `coverage/lcov.info` covering every path | The coverage reports `dev coverage` judges the branch's lines by, each with the paths it covers; `false` declares the project has none. See [Coverage](coverage.md). |
| `plan` | map, see [plan](#plan) | no | none | The project's policy for the drivers that build its plans from this checkout (`dev plan build`): how many rework passes a driver spends on one conflicting or red PR. See [Agents](agents.md#driving-a-plan). |

### engine

| key | type | required | default | meaning |
|---|---|---|---|---|
| `cpus` | integer | no | none | CPUs the engine needs. |
| `memory_gib` | integer | no | none | Memory the engine needs, in GiB. |
| `disk_gib` | integer | no | none | Disk the engine needs, in GiB. |

### agent

| key | type | required | default | meaning |
|---|---|---|---|---|
| `models` | map of verb → string | no | none | The model id the agent is set to when the named dev verb (`run`, `split`, `build-node`) drives it and nothing higher names one (`DEV_AGENT_MODEL`, `--model`, a build node's `model:`). Beats the deployment's `agent.models.default`. |
| `mcp.allow` | list of [MCP server](#mcp-server) | no | none | The MCP servers passed to the agent as ACP `mcpServers` when the session opens. Nothing outside this list reaches the agent from dev. |

#### MCP server

| key | type | required | default | meaning |
|---|---|---|---|---|
| `name` | string | yes | — | The server's name, as the agent sees it. |
| `command` | string | yes | — | The executable that starts the server. |
| `args` | list of string | no | `[]` | Its arguments. |
| `env` | list of string | no | `[]` | Environment variable *names* whose values, read from dev's own environment at session open, the server is started with. A variable unset there is left out. |

### coverage

`coverage:` names the LCOV reports the project's suites write and the
paths each one covers. `dev coverage` judges an added or changed line by
the first report whose `covers:` matches its path. Omitted, one report at
`coverage/lcov.info` covers every path; `coverage: false` declares the
project has no coverage, and `dev coverage` exits 0 with a note.

```yaml
coverage:
  reports:
    - path: coverage/lcov.info
      covers: [lib/, bin/]
    - path: build/coverage/lcov.info
      covers: [src/, include/]
```

| key | type | required | default | meaning |
|---|---|---|---|---|
| `reports` | non-empty list of [report](#report) | yes | — | The reports, first match deciding. |

#### report

| key | type | required | default | meaning |
|---|---|---|---|---|
| `path` | string | yes | — | The report's path, relative to the repository root. |
| `covers` | list of path patterns, gitignore syntax | no | every path | The paths this report judges. A line whose path no report covers is unjudged: a note at a terminal, exit 1 in CI. |

A value other than `false` or a map, a key other than `reports`, or a
report with keys other than `path` and `covers` is refused at load.

### plan

```yaml
plan:
  rework: 3
```

| key | type | required | default | meaning |
|---|---|---|---|---|
| `rework` | positive integer | no | `3` | The rework passes a local `dev plan build` driver spends on one built node's PR that reads 💥 conflicting or ❌ red before it stops and leaves the PR to a hand. The count is one comment on the PR; `dev plan resume <node>` resets it, `dev plan rework <node>` asks one more pass regardless. |

The block is read from the checkout the driver runs in, at the driver's
start. A value other than a map, a key other than `rework`, or a
`rework` that is not a count of one or more is refused there (`dev.yml
\`plan: rework:\` is a count of passes, one or more, not 0`). Unlike the
rest of this file, the block is not read by the project's own commands:
it is the project's policy for the drivers that build its plans, as the
machine's `plan.runner`, `plan.jobs` and `plan.watch_tick` settings are
the machine's.

## Commands

A command spec has `run`, `commands`, or both.

| key | type | required | default | conflicts / requires | meaning |
|---|---|---|---|---|---|
| `desc` | string | no | `(no description)` | — | One line, shown in listings. |
| `run` | string (shell command) | one of `run`, `commands` | — | — | Run from the repo root. Extra arguments to `dev <cmd>` are appended verbatim, flags included. |
| `commands` | map of name → command, any depth | one of `run`, `commands` | — | no child named `help`; refused with `repl` | Nested specs. With `run` beside it, bare `dev <cmd>` runs `run` and a first argument that is not a child's name is forwarded to it. Without `run`, bare `dev <cmd>` prints usage. |
| `repl` | boolean | no | `false` | refused with `commands` | `true` for consoles and other interactive sessions: the command is exec'd directly, with no `✓ Done` footer. |
| `environment` | image name \| `host` | no | the project's default | — | Where the command runs: an `image` name from `dependencies.rb`, or `host`. See [Where commands run](#where-commands-run). |
| `hidden` | boolean | no | `false` | — | `true` keeps the command callable but out of listings. For plumbing other commands call. |
| `target` | target name or pattern | no | none | `test` and `style` only; requires `targets:`; refused with `run` or `commands` | The target `dev test` / `dev style` runs instead of a script. See [Checks that run a target](#checks-that-run-a-target). |

### Checks that run a target

`test` and `style` may name a target instead of carrying a script:

```yaml
commands:
  test:
    desc: Run the tests
    target: snappy-tests
```

With `targets:` declared, the entry is a **check** and leaves the command
tree: `dev test` is `dev run snappy-tests` under the check's name — the
target's `run:` is the body, after what the target demands of the lock is
installed, what it `depends_on:` is built and its builder has run
([`dev run`](lifecycle.md#dev-run)). The check takes `run`'s flags
(`--no-build`, `--runner`, `--container`) and the words after `--`, which
reach the `run:` command as given: `dev test -- --seed 7` is `dev run
snappy-tests -- --seed 7`, and exits with its status. The name is read as
`dev run` reads a positional, under the one-value rule: it must spell a
declared target with a `run:`, and may leave a platform open only when
what is left runs on this host as one target. `run:` or `commands:`
beside `target:` is refused: the target's `run:` is the body, and a check
has no children. `target:` on any other command is refused, as is a
`test` or `style` with `target:` in a project without `targets:`. A
`test` or `style` without `target:` is the plain command it always was.

### Where commands run

A project whose lock pins an `image` block runs commands in a container of
that image unless told otherwise. `environment:` names the image, or `host`
for this machine via `shadowenv exec` (provisioning, deploying, the editor).

When `environment:` is omitted: the project's one image if the lock pins
exactly one; the host if it pins none; refused, with both names listed, if
it pins several. `host` is a reserved name; an image cannot be called that.

Every `environment:` is checked against the lock when `dev.yml` loads, so a
typo fails at `dev help`, not on first run. `dev help` shows each command's
resolved environment as a trailing column — `host`, `myproject-linux`, or
`myproject-linux (container)` when running from here crosses into one.

A host that was itself provisioned from the image runs its commands
natively; see [the host rule](containers.md#the-host-rule).

### Commands on a builtin's name

A project spec on a builtin's name merges with it. `run:` runs after the
builtin's body (the usual case is `up:`), and both receive the words as
typed: the builtin reads the flags it declares (`dev up --except project`
still leaves the project group out), the script gets every word, and a
flag the builtin does not declare is the script's. Subcommands merge child
by child: new children are added, same-named children replace the
builtin's. `up:` with only `commands:` keeps bare `dev up` as the builtin
and adds the children.

## Targets

A **target** is one thing the project builds, runs or packages: the
client for win64 in release, the editor for macos, the gem. One entry of
`targets:` is a **declaration**: it names the targets it declares in
one go, varying over two optional axes, `platforms` and `configs` — one
target per combination, named `<declaration>[-<platform>][-<config>]`.
A declaration with neither axis is its one target. A **build** is what
`dev build <target>` produces.

```yaml
targets:
  cellbound-3d-editor:
    desc: Editor (dev test, the fast loop)
    platforms:
      linux64: { environment: cellbound-3d-linux }
      macos: { environment: host, deps: [editor, project], exports: [project, editor] }
    builder: ./bin/build-editor
    run: ./bin/editor.sh
    packager: none
  cellbound-3d:
    desc: Client
    platforms: [win64, linux64]
    configs: [dev, release]
    environment: cellbound-3d-linux
    builder: ./bin/build
  snappy-steam:
    desc: Client mod against the Steam game
    platforms: [win64]
    builder: ./bin/build.sh
    run: ./bin/run-tests.sh
    packager: as-is
  ue-toolchain:
    desc: The engine toolchain tarball
    builder: ./publisher/build.sh
    packager: { archive: { split: 2GiB } }
  combatmode:
    desc: The addon, zipped by its own script
    builder: ./bin/layout
    packager: ./bin/zip-addon
  rspock:
    desc: The gem
```

A declaration has three **ports** — a builder, a launcher (`run`) and a
packager — shared by its targets, each declared under one key named for
the port. The value
says how the port is filled: a string is a **script** (a shell command
run from the repo root), a built-in's name or a map of one built-in's
name to its options is that **built-in**.

A declaration has five **edge keys** — `environment`, `deps`, `exports`,
`depends_on` and `carries` — that say where its targets are placed and
what they consume, export, build on and carry. They live in one of two places: at the
declaration level, shared by every target (`cellbound-3d` above), or
inside each platform's block when `platforms:` is a map (the editor
above). See [Edges per platform](#edges-per-platform).

| key | type | required | default | conflicts / requires | meaning |
|---|---|---|---|---|---|
| `desc` | string | no | `(no description)` | — | One line. |
| `platforms` | list of `win64` \| `linux64` \| `macos`, or a map of those to a block of edge keys | no | none: the targets carry no platform segment | no id twice; a map refuses `environment`, `deps`, `exports`, `depends_on` or `carries` beside it | The target platforms the declaration builds for ([Two platforms](#two-platforms)). Order carries no meaning. As a map, each platform's block holds that platform's edge keys, with the same defaults as at the declaration level; `{}` is a platform with the defaults. |
| `configs` | list of `debug` \| `dev` \| `release` | no | none: the targets carry no config segment | no id twice | The configs the declaration builds in. Order carries no meaning. |
| `environment` | image name \| `host` | no | the project's default, as for a command | — | Where the targets build and run — the environment whose rows they consume ([Two platforms](#two-platforms)): one value for every target here, or one per platform inside each `platforms:` block. |
| `builder` | string \| `fleet` \| map | no | the checkout's tracked files (`git ls-files`; nothing ignored or untracked ships) | — | How the **stage** — the runnable, laid-out output — is made. A built-in by name, or `{ <name>: { options } }` for one with options; any other string is a script writing the stage into `$DEV_STAGE`. See [Builders](#builders). |
| `run` | string | no | none: the targets are never executed, and `dev run` refuses them by name | — | How a target's stage is **executed** (`dev run <target> [-- <arg>…]`): a command run from the repo root with the stage at `$DEV_STAGE`, the words after `--` appended. Runs where the target is placed, with the locked deps activated, after the builder has run (`--no-build` skips it). A map is refused: dev has no built-in launcher. See [`dev run`](lifecycle.md#dev-run). |
| `packager` | string \| `archive` \| `as-is` \| `none` \| `rubygem` \| map | no | `archive` | — | How the stage becomes the **archive**. A built-in by name, or `{ <name>: { options } }` for one with options; any other string is a script writing the archive at `$DEV_ARTIFACT` plus the extension it chooses. See [Packagers](#packagers). |
| `deps` | list of group names | no | `[build, project]` with a `builder`, `[]` without | each a group the lock pins in (`project` and `build` always admitted) and exists where the targets are placed; no name twice | The lock groups the targets consume: what installs before one is built or run. Declared, the list replaces the default — `[]` consumes nothing. See [Edges between targets](#edges-between-targets). A group resolves within the targets' environment: its rows inside that environment's block plus its universal rows ([Scoping a declaration](dependencies.md#scoping-a-declaration)). Within a pin that locks several targets, the ones fetched are the targets' platforms' ([Dependency targets](#dependency-targets)). For a target shipped through a channel whose destination installs dependencies by name, these groups are also what the destination installs: `deploy brew` renders them as the formula's `depends_on` and `resource` lines ([brew](lifecycle.md#brew)). |
| `exports` | list of group names | no | `[project]` | as `deps` | The lock groups a target that `depends_on:` one of these gets with it. Naming a group here alone never installs it: it enters along an edge. |
| `depends_on` | list of target names | no | none | each names exactly one declared target; no cycle; no name twice; a cross edge's platform is one the consumer's environment executes | The targets built before these: their stage is in place and their `exports` installed. A bare declaration name (`app`) from a target with a platform is that platform's target (`app-win64` from the win64 one); a qualified name (`pak-tool-linux64`) is that target, and of another platform a **cross edge** — a build-host tool. A name still admitting several targets (`snappy-editor` from a platform-less target, or from a platform it has no target of) is refused with the targets to pick. See [Edges between targets](#edges-between-targets). |
| `carries` | list of target names | no | none | each names exactly one declared target, read as a `depends_on` name is; no name twice | The targets whose `exports:` these targets' archives carry as data, apart from their own `exports:`. Nothing of a carried target is built, installed or inherited; a publisher installing the archive writes the carried pins beside the installed tree, and the tool installed from it reads them there. See [Carrying pins for a tool](#carrying-pins-for-a-tool). |

### Edges per platform

A declaration's platforms may differ in where they build, what they
consume, what they export, or what they build on: the editor runs in the
Linux image on linux64 and on the host on macos; a test runner's win64
target consumes the Windows SDK group and builds on the win64 app, its
linux64 target the Linux SDK group and the linux64 app. `platforms:`
written as a map gives each platform a block of the four edge keys:

```yaml
targets:
  app-tests:
    desc: The app's tests, each platform against its own build
    platforms:
      win64:
        environment: cellbound-3d-win
        deps: [build, project, test, sdk_win]
        depends_on: [app]
      linux64:
        environment: cellbound-3d-linux
        deps: [build, project, test, sdk_linux]
        depends_on: [app]
    builder: ./bin/build-tests
    run: ./bin/run-tests.sh
    packager: none
```

A bare name inside a block is the block's platform's target: `app` in
the win64 block is `app-win64`, in the linux64 block `app-linux64`
([Edges between targets](#edges-between-targets)). The two blocks above
differ only in their groups and environment, so the flat form —
`platforms: [win64, linux64]` with one `depends_on: [app]` beside it —
spells the same two edges when the groups agree.

The two forms are exclusive: with the map, every edge key lives inside
a platform's block, and `deps:` (or any of the four) beside the map is
refused at load naming the move. A block may leave any key out and gets
the key's default — `deps` is `[build, project]` when the declaration
has a `builder`, `environment` the project's default — so
`linux64: {}` is a platform with the defaults. The declaration's name,
`desc`, `builder`, `run`, `packager` and `configs` are never per
platform; one inside a block is refused.

A load error inside a block names it: a group the lock does not declare
in the linux64 block is reported as `targets.app-tests.platforms.linux64.deps`,
a cycle through one platform's `depends_on:` with the target names it
runs through (`app-win64 → tool-win64 → app-win64`).

### Edges between targets

A declaration says what it consumes from the lock and what it needs built
first; together these are the project's dependency graph, read against the
lock and the declared targets when `dev.yml` loads.

```yaml
targets:
  snappy-editor:
    platforms: [linux64, macos]
    builder: ./bin/build.sh
    run: ./bin/editor.sh
    exports: [project, runtime]
  snappy-tests:
    run: ./bin/test.sh
    deps: [test]
    depends_on: [snappy-editor-linux64]
```

`deps` is what a target's own build and run install: a declaration with a
`builder` consumes the toolchain and the root group by default; one
without consumes nothing. `exports` is what a dependent gets by depending
on it — the root group by default. The groups a target installs are its
`deps`, then for every target it `depends_on`, transitively, that target's
`deps` and `exports`: `snappy-tests` above installs `test`, `build`,
`project` and `runtime`, and builds `snappy-editor-linux64` first. A group
named only under `exports` installs only when reached along an edge.

#### Naming the target depended on

A `depends_on:` name is read from the platform of the target naming it.
A bare declaration name is the **same-platform target**: `depends_on:
[app]` from `tests-win64` is `app-win64`, and from the flat form
`platforms: [win64, linux64]` it is each platform's own `app`. A
qualified name is that target wherever it is read from:
`depends_on: [pak-tool-linux64]` from `app-win64` is a **cross edge**,
the dependency a build-host tool the consumer's build runs. The
refusal of a name leaving a target open applies only when no
same-platform target exists: `depends_on: [snappy-editor]` from the
platform-less `snappy-tests` above spans two targets and is refused
naming them; so is a bare name from a win64 target of a declaration
with no win64 target. The config axis is never inferred: a declaration
with `configs:` is named with its config.

A cross edge's dependency must be executable where the consumer builds:
its target platform is one the consumer's environment platform
executes, checked at load naming both targets (`` `app-win64` depends on
`pak-tool-linux64` across platforms, and the win64 host, where
`app-win64` builds, does not execute linux64 ``). A win64 build placed
in the Linux image may depend on `pak-tool-linux64` (the image executes
linux64); the same edge from a host-placed win64 build is refused, as a
win64 host executes win64 alone; an edge to `mac-tool-macos` from a
build in a Linux image is refused. Which environment the dependency
itself is placed in is not asked: a cross edge may name a target built
in another environment, and `dev build` builds it there
([Dispatch resolution](lifecycle.md#dispatch-resolution)). A
same-platform edge, or one from or to a platform-less target, crosses
nothing and is never checked.

Where a target names a group decides what the group is to it. The three
cases are CMake's three visibilities:

| group named in | CMake | installed for this target | inherited by a target that `depends_on:` it |
|---|---|---|---|
| `deps:` and `exports:` | PUBLIC | yes | yes |
| `deps:` only | PRIVATE | yes | no |
| `exports:` only | INTERFACE | no | yes |

A group needed by the targets that build on this one goes in `exports:`;
a group only this target's own build or run needs goes in `deps:` alone.
A library whose targets have no builder and whose ungrouped pins exist
for what depends on them needs neither key: no builder, so `deps` is
empty; an artifact, so `exports` is `[project]`. There is no finer
visibility than these three: an edge carries the dependency's whole
closure.

`exports:` is also what a target's archive carries across the release
boundary. `release.json` records, per archive, the pins of the groups the
build's target exports and of those the targets it `depends_on:` export,
each at its address, exact version and locked targets
([One build](lifecycle.md#one-build)). Its `deps:` stay out: nothing of
the target is built on the consuming side. The interpreters, the gems
and pip pins under them, and images stay out whichever group holds them.
A project consuming the release through a `gh` row gets the exported
pins in its own lock, as a target in the same project inherits a
sibling's exports along a `depends_on:` edge; it declares the one `gh`
row and nothing beside it ([Groups](dependencies.md#groups)). A project
whose target exports the group holding its `ficsit "SML"` row releases
that pin with the archive; a consumer's `gh` row on the release locks
SML, every published target of it, without a row of its own.

### Carrying pins for a tool

`carries:` names targets whose exported groups ride in this target's
archive as data. It is for a target that ships a tool which itself
installs dependencies for its users: the tool's archive carries the pins
of the tooling it will need, and the tool reads them from its installed
tree rather than from a lock it would have to ship.

A carried target is not built on. Nothing of it enters the carrier's
`deps:`, its closure or its `exports:`; `dev build` does not build it
first, and a consumer of the carrier's release inherits none of it.
`release.json` records the carried pins per archive under `carries`, by
group, apart from `exports`; a store artifact's shipment reads them from
this host's lock. A pin carried keeps the placement its lock recorded,
so a tool held on one host installs on that host alone. The brew
publisher writes the carried pins into `libexec/<target>/carried-exports.json`
when it renders a formula's install region
([brew](lifecycle.md#brew)).

dev's own `dev.yml` is the case: `xcode-integration` and
`wwise-integration` own and export the groups pinning `xcodes` and
`wwise-cli`, and `dev-core` carries both, so the installed dev holds the
tooling versions dev locked and a project's resolve mints each need from
them ([Integration tooling](deps-architecture.md#integration-tooling)).
`fleet-integration` is the same shape with no group yet — the fleet's
tooling is `gh`, which `runtime` pins — declared `deps: []`, `exports:
[]` so that carrying it carries nothing until it owns one (a bare
target exports `project`).

```yaml
targets:
  dev-core:
    carries: [xcode-integration, wwise-integration, fleet-integration]
  xcode-integration:
    packager: none
    deps: [xcode]
    exports: [xcode]
```

The closure is derived, never declared. For a target `T`:

```
deps(T)    = T.deps      if declared
           | [build, project]  if T has a builder:
           | []
exports(T) = T.exports   if declared | [project]
closure(T) = deps(T) ∪ ⋃ over D in depends_on(T): closure(D) ∪ exports(D)
```

A verb acting on `T` installs the pins of `closure(T)` and the image
`T` is placed in — that image and no other: an `image` block is pinned
in the root group, and a closure naming `project` for the Python or the
Ruby in it does not pull the container beside them. A group is what it
declares, and dev reaches into no other group on a target's behalf: a
closure whose pip pins have no `python`, or whose gems have no `ruby`,
is refused at load naming where the lock's interpreter is — declare it
in the tools' group (`group :style do python "3.12"; pip "clang-format"
end`), or name the group that holds it in `deps:`. `deps:` replaces the
default rather than adding to it:
a builder target wanting the project's pins plus a private group writes
`deps: [project, extra]`; one wanting neither writes `deps: []`. A target
without a `builder:` has no default and names what it needs, so a lint
target inherits nothing it did not ask for.

A group named in `deps:` is read within the target's environment: the
rows an environment block of `dependencies.rb` holds under that name
plus the group's universal rows, the ones outside every block
([Scoping a declaration](dependencies.md#scoping-a-declaration)). One
group name is one purpose across environments, each environment
supplying its half: `deps: [build]` on a target in the Linux image
installs the image's `build` rows and the universal ones, and nothing
of a `host :darwin` block's. A target placed on the host lands on the
host of the OS that produces its platform — a `macos` target on
`environment: host` on the Mac's — or, with no platform, on either.

The checks at load: a group the lock pins nothing in is refused listing
the lock's groups (`project` and `build` are admitted whether or not the
lock pins in them, since a builder's default names them); a group in
`deps:` that exists only in other environments than the target's is
refused naming the target, the group and the environments that hold it
(`` `cellbound-3d-editor-linux64`: `deps:` names `editor`, which exists
only in `host :darwin` ``) — place the target where the group is, or
declare rows of the group in the target's environment, or outside every
block; a `depends_on` name that spells no target, or that leaves an
axis open with no same-platform target to read it as, is refused the
way `dev run` would refuse it; a cycle is refused naming its path; a
cross edge whose dependency the consumer's environment cannot execute
is refused naming both targets and the environment; a closure whose pip
pins or gems have no interpreter in it is refused naming the group that
pins one. The three that read the lock — the group it does not pin, the
group it holds elsewhere, the interpreter it does not hold — are the
lock out of
step with `dev.yml`, and are reported rather than exited on: the message
goes to stderr once, the targets stay unbound (`dev build`, `dev up
--target` refuse naming the relock), and `dev deps update` is served, so
`dependencies.rb` and `dev.yml` are edited in one sitting and the lock
catches up after. The others are `dev.yml`'s own faults and fail the
load.

What reads the graph: `dev build <target>` installs the groups the
target's closure names (and the image its build is placed in) before
anything else, then builds each target it `depends_on:` first, in order,
each as `dev build <dependency>` where that dependency's own placement
says, then runs the builder; `dev run` and `dev package`, which build
first, go through the same make; `dev up --target <t>` and `dev deps
install --target <t>` install the closure alone ([Installing for a
target](dependencies.md#installing-for-a-target)). A declaration with
neither `deps:` nor edges installs nothing in particular and builds as a
lone target does. See [The dependency graph](lifecycle.md#the-dependency-graph).

### Target names

Targets are named `<declaration>[-<platform>][-<config>]`, with a
segment present exactly when the declaration has that axis:
`cellbound-3d-win64-release`, `cellbound-3d-editor-macos`, `rspock`. A
partially qualified name is a pattern over the targets it leaves open:
a verb accepts one when it leaves one target in the verb's scope
([Naming a target](lifecycle.md#naming-a-target)); a release or a
channel's `targets:` takes it as "every one of these". A dependency's
targets are named in the same grammar, with a role where the publisher
has one (`SML-server-linux64`), and `dev deps path` reads its operand
under the same rule ([Dependency targets](#dependency-targets)).

Validation: a declaration's name is lower-case alphanumeric segments
joined by single dashes and may not end in a platform or config id. With
targets declared, `commands: build:`, `commands: run:` and `commands:
package:` are refused at load (the verbs are derived), and no command
may be named like a target. A
`targets:` block this dev cannot read is refused by the verbs it implies,
not at load: see [dev.yml is read by older
devs](#devyml-is-read-by-older-devs).

### Dependency targets

What a dependency publishes are its **targets**, named
`<dependency>[-<role>][-<platform>]`: a ficsit mod publishes `SML-win64`,
`SML-server-win64` and `SML-server-linux64`; a Steam depot is
`SatisfactoryServer-linux64`; a gem, a source tree or an Xcode has one
target named by the dependency alone. Which of them a row locks is the
manifest's say — every published target unless the row's `targets:`
names some ([Dependency targets](dependencies.md#dependency-targets)).
Which of the locked ones an install fetches is this file's: the targets
in the ask say what platforms they build for.

A target with no platform is fetched by every install. A platform-bound
one is fetched where its platform is what the installing environment
executes — the host's OS, or the image's inside a build container — and
for the platforms its pin's group is consumed at: the asked target's
own platform for the groups in its `deps:`, and along each
`depends_on:` edge the **exporter's platform** for that dependency's
`deps` and `exports`, since a group reached along an edge is consumed
by the target that exports it, where it builds.

```yaml
targets:
  snappy:
    platforms: [win64]
    builder: ./bin/build.sh
  snappy-server:
    platforms: [win64, linux64]
    builder: ./bin/build.sh
  snappy-tests:
    run: ./bin/test.sh
    depends_on: [snappy-server-linux64]
```

`dev build snappy-server-linux64`, and `dev run snappy-tests` through
its edge, fetch `SML-server-linux64` on a Mac, a Linux box or a
container alike. `dev build snappy-win64` fetches the two win64 targets,
`SML-win64` and `SML-server-win64`, and on a Linux build host
`SML-server-linux64` beside them. Across a cross edge the platforms
part by group: a `pak-tool-linux64` that `app-win64` builds on has its
`deps` and `exports` fetched for linux64, where the tool is built and
run, and `app`'s own `deps` for win64 — a pin in `project`, consumed
by both, is fetched for both. `dev up` with no `--target` fetches
for every platform a declared target builds for. A target the install
leaves in the lock is noted once per pin with what the install was for,
and `dev deps path` of it names the install that fetches it.

A `builder:`, `run:` or `packager:` script reaches a locked target by
name, under the one-value rule the verbs follow: `dev deps path
SML-server-linux64` prints its path; `dev deps path SML` is refused
naming the three to pick from; the target for the build's own platform
is spelled with the axis variable (`dev deps path
DepotDownloader-$DEV_PLATFORM`). The integration qualifies the name only
when two pins publish it — a gh source tree and a ficsit mod both named
`SML` — and the refusal says so (`dev deps path ficsit SML-win64`). The
verb's reference: [`dev deps path <target>`](dependencies.md#dev-deps-path-target).

A fetched tree that needs transforming before the project can use it —
an engine compiled from source, headers laid out for a `.Build.cs` — is
a target of this file with a `builder:` whose `deps:` names the row's
group; the script reads the tree at `$(dev deps path <target>)` and
writes its result into `$DEV_STAGE`. The manifest holds no recipe
([Materialization leaves the manifest](dependencies.md#materialization-leaves-the-manifest)),
and a target that depends on the transformed one gets it along the
edge, built where its environment says.

```yaml
targets:
  sml-headers:
    desc: SML's public headers, laid out for the mod's Build.cs
    deps: [build, project]
    builder: ./bin/layout-sml-headers   # reads $(dev deps path gh SML), writes $DEV_STAGE
    packager: none
  snappy-server:
    platforms: [win64, linux64]
    builder: ./bin/build.sh
    depends_on: [sml-headers]
```

### Two platforms

Two platforms are in play for every build, and every page of these docs
uses the two names below for them.

The **target platform** is what a build's output is for: `win64`,
`linux64` or `macos`. It is the declaration's `platforms:`, the segment
in the target name, `$DEV_PLATFORM` in a script, and what selects a
dependency's target inside a pin (`SML-win64` for a win64 build;
[Dependency targets](#dependency-targets)).

The **environment platform** is where a build runs: an image's docker
platform, read from its base ([image](dependencies.md#image)), or the
OS of the machine for a target on `environment: host`. Snappy's `win64`
build runs in a Linux image and fetches `SML-win64` into that image's
data root; both platforms are true at once.

An **environment** is a base plus the rows installed into it, declared
in `dependencies.rb` as an `image "name", from: do … end` block or a
`host :darwin do … end` / `host :linux do … end` block ([Scoping a
declaration](dependencies.md#scoping-a-declaration)). A `host` block
names its environment by the OS it is, an environment platform;
`environment: host` here is the host environment of the machine the
target lands on, so a `macos` target on `host` is the `host :darwin`
one.

A target's platform asks two things of its environment. Whether the
environment can **produce** it is the project's claim: placing a target
in an image says the rows in the image's block build that platform, and
the build proves it; dev checks nothing at load, and an image declares
no list of what it emits. `host` produces the platform this machine is:
a host-placed `macos` build is refused on a Linux box when a verb asks
for it, never at load, because the same `dev.yml` loads on every
machine. Whether the environment can **execute** it is an OS fact, asked
by `dev run`: the environment platform must be the target platform, so a
Linux image cross-building `win64` runs no win64 binary ([`dev
run`](lifecycle.md#dev-run)). A `depends_on:` edge to a target of
another platform asks the same of the consumer's environment
([Consumption catalog](#consumption-catalog), shape 8).

### Consumption catalog

The shapes a `targets:` declaration takes, by what varies across its
platforms. Each pairs with a placement shape in `dependencies.rb`, named
by letter from the [Placement
catalog](dependencies.md#placement-catalog). The rules the shapes
follow: [Edges per platform](#edges-per-platform) for where the five
edge keys live, [Edges between targets](#edges-between-targets) for what
`deps:`, `exports:` and `depends_on:` mean.

**1. One platform, native.** `platforms: [macos]` with `environment:
host`. The target builds and runs on a Mac; `deps:` resolves in the
`host :darwin` block (E) plus the universal rows.

```yaml
mac-editor:
  platforms: [macos]
  environment: host
  deps: [editor, project]
  builder: ./bin/build-editor
```

**2. One platform, in an image.** `platforms: [linux64]` with
`environment: app-linux`. `deps:` resolves in the image's block (D)
plus the universal rows.

**3. Several platforms, one environment cross-compiles.** Flat: every
platform shares its edges, and the one environment produces each of
them.

```yaml
app:
  platforms: [win64, linux64]
  environment: app-linux
  deps: [build, project]
  builder: ./bin/build.sh
```

**4. One environment per platform.** Nested, `deps` repeated. With H's
second form — one `sdk` group inside each image's block — both blocks
name `sdk` and the environment picks the right SDK.

```yaml
app:
  platforms:
    win64:   { environment: app-win,   deps: [build, project, sdk] }
    linux64: { environment: app-linux, deps: [build, project, sdk] }
  builder: ./bin/build.sh
```

**5. One environment, platform-split dependencies.** With H's first
form — two groups inside one image's block — nested, `environment`
repeated, and each platform's block picks its group.

```yaml
app:
  platforms:
    win64:   { environment: app-linux, deps: [build, project, sdk_win] }
    linux64: { environment: app-linux, deps: [build, project, sdk_linux] }
  builder: ./bin/build.sh
```

**6. Both vary.** Nested, every edge key per platform: the `app-tests`
declaration under [Edges per platform](#edges-per-platform).

**7. Same-platform edge.** A bare declaration name under `depends_on:`
is the target of the same platform: `depends_on: [app]` in the win64
block is `app-win64`, in the linux64 block `app-linux64`;
`depends_on: [app-win64]` spells the same edge out. Flat when nothing
else differs: `platforms: [win64, linux64]` with one
`depends_on: [app]` beside it is the two same-platform edges.

**8. Cross edge, a build-host tool.** A qualified name of another
platform is a tool the consumer's build runs, so its target platform
must be one the consumer's environment platform executes
([Two platforms](#two-platforms)): the Linux image executes the
linux64 pak tool while cross-building win64. Flat when every platform
needs it.

```yaml
pak-tool:
  platforms: [linux64]
  environment: app-linux
  builder: ./bin/build-pak-tool.sh
app:
  platforms: [win64, linux64]
  environment: app-linux
  deps: [build, project]
  depends_on: [pak-tool-linux64]
  builder: ./bin/build.sh
```

**9. Exports that differ per platform.** Nested; the Mac editor exports
the `editor` group to what builds on it, the Linux one the root group
alone.

```yaml
cellbound-3d-editor:
  platforms:
    linux64: { environment: cellbound-3d-linux }
    macos:   { environment: host, deps: [editor, project], exports: [project, editor] }
  builder: ./bin/build-editor
  run: ./bin/editor.sh
  packager: none
```

**10. A check that runs only on Macs.** With E: the check names the
platform and the host, and consumes the group the darwin block holds.
`dev test` on a Linux box refuses it naming the platform
([Where a check runs](lifecycle.md#where-a-check-runs)).

```yaml
targets:
  asset-check:
    platforms: [macos]
    environment: host
    deps: [asset]
    run: ./bin/check-assets.sh
    packager: none
commands:
  test:
    target: asset-check
```

**11. A platform-less target.** A gem, a recipe, a check whose edge
names the platform: flat only, since a `platforms:` map has no block to
hold the edges.

**12. Configs beside platforms.** `configs: [dev, release]` stays at the
declaration level beside a `platforms:` map: configs multiply the
targets (`app-win64-dev`, `app-win64-release`, `app-linux64-dev`,
`app-linux64-release`), never the edges.

```yaml
app:
  configs: [dev, release]
  platforms:
    win64:   { environment: app-win }
    linux64: { environment: app-linux }
  builder: ./bin/build.sh
```

**13. Consuming a library's release.** One `gh` row in this project's
manifest; the pins the library's target exports arrive in this lock,
and this project's environments place them (K). What a shared library
C is to a library A decides whether a consumer B gets it:

| C is to A | A's `deps:` | A's `exports:` | B's lock gets C |
|---|---|---|---|
| used internally, bundled into A's stage | names C's group | not | no (PRIVATE) |
| in A's public headers, or loaded at run time and not bundled | names it | names it | yes (PUBLIC) |
| unused by A, required of A's users | not | names it | yes (INTERFACE) |

A diamond — B also declares C — is one pin; both constraints must admit
one version, or `dev deps update` refuses naming the pin and both asks.

### Builders

| `builder` | result |
|---|---|
| absent | The checkout's tracked files, copied into the stage with their modes and symlinks kept. |
| `fleet` | The stage is one file, `plan.yml`: the plan of a fleet — the repo's pools file joined with the runner roles its lock pins. `{ fleet: { pools: <path> } }` names the pools file, relative to the repo root; `pools.yml` when omitted. The repo keeps a `VERSION`: the plan's generation is the fleet's version. See [The fleet](runners.md#the-fleet). |
| any other string | A script, run from the repo root, that writes the stage into `$DEV_STAGE`. See [The build script's environment](#the-build-scripts-environment). |

### Packagers

| `packager` | result |
|---|---|
| `archive` (default) | `<target>.zip` of the stage's contents, symlinks kept; or, with options, a `.tar.zst`, split or whole, over a selection of the stage. See [archive](#archive). |
| `as-is` | The stage already is the archive (Alpakit's zip, a build script's `.gem`): its one file is adopted as `<target>.<ext>`. `{ as-is: { kind: gem } }` says what that file is — `archive`, `gem` or `image` — so a channel over the target is checked when the project loads; without `kind:`, the publisher checks the file when it ships. |
| `none` | Built, never shipped. Invisible to `package`, `release` and `deploy`. |
| `rubygem` | The target is a gem: `gem build` in `<root>/` of the stage over `<name>.gemspec`, the file `dev deps update` writes and maintains, written as `<target>.gem`. `{ rubygem: { name: …, root: …, files: … } }` names the gem, its directory and the files it ships. A gem target needs no `builder:`: the stage is the checkout's tracked files, so the gemspec's selection sees what a release ships. See [rubygem](#rubygem). |
| any other string | A script, run from the repo root, that writes the archive at `$DEV_ARTIFACT` plus the extension it chooses. |

For a packager script with a twist on the default, the hidden `dev pack
DIR [--out STEM] [--format zip|tar] [--split SIZE]` archives any directory
and prints the files it wrote.

dev removes the previous packaging's `$DEV_ARTIFACT.*` files before the
script runs, and reads back whatever `$DEV_ARTIFACT.*` files are there
after it: a release keeps a hard link to the archive it attached, and a
write into the existing file would change the release's copy — which
`deploy --release` would then detect and download again. A script that
writes a fresh file (`zip`, `tar`, `dev pack` all do) needs nothing more.

### archive

`packager: archive` takes no options; `packager: { archive: { … } }`
takes these:

| key | type | required | default | meaning |
|---|---|---|---|---|
| `format` | `zip` \| `tar` | no | `zip` | `tar` writes `<target>.tar.zst`; needs `zstd` on PATH |
| `split` | size (`2GiB`) | no | none | `tar` only; cuts into `.00`, `.01`, … under the size plus a `<target>.MANIFEST` of SHA-256s; refused with `zip` |
| `vendor` | boolean | no | `false` | a frozen `bundle install` of the runtime groups (`BUNDLE_WITHOUT=development:test`) into the stage's `vendor/bundle` before archiving; requires `dependencies.rb` and `deps.lock` in the stage |
| `files` | list of gitignore-syntax patterns | no | the whole stage | applied in order, `!` negating; a bare directory means its contents; paths unchanged; an empty selection is refused with the patterns named |

`split:` alone selects the tar format: `{ archive: { split: 2GiB } }` is
`{ archive: { format: tar, split: 2GiB } }`.

`vendor: true` runs the `bundle install` under the project's Ruby, so the
asset ships the tool's gems and the install writes launchers only (see
[Self-contained trees](dependencies.md#self-contained-trees)).

`files:` archives only the stage's files the list selects, at their
stage paths — nothing is rerooted: `{ archive: { files: [/bin, /lib,
/VERSION, "!lib/scratch"] } }`. Patterns are in gitignore syntax and
follow three rules: they apply **in order**, the last matching pattern
deciding; a leading `!` **negates**; a **directory means its contents**
(`/bin` is every file under `bin/`). As in gitignore, a pattern with no
slash matches at any depth (`lib` also takes `test/lib`); a leading or
inner slash anchors it at the stage root. A list with no positive
pattern starts from everything (an exclude-only list, like a
`.npmignore`). With `vendor: true` the list also sees `vendor/bundle`, so
list `vendor` to ship it. The selection is what the build's channels
are shown before the archive is written: a target the `gh` channel
accepts that ships `dependencies.rb` must list `deps.lock` beside it, or
`dev package` refuses it naming the channel and the lock
([`dev package`](lifecycle.md#dev-package)).

A target whose shippable tree is a selection of the checkout needs no
`builder:`: the checkout's tracked files are the stage, and `files:`
says which ship. dev's own `dev.yml` is the example — `dev-core` lists
`/bin`, `/lib`, `/share`, `/VERSION`, `/LICENSE`, `/README.md`; the `dev`
deployment lists `/deploy/d3mlabs/config.yml`, `/deploy/d3mlabs/Brewfile`,
`/LICENSE`, `/README.md`, and its formula installs them by those paths.

A target that ships agent skills lists `/skills` among its files: a
consumer's `dev up` scans each installed pin's tree at `skills/*/SKILL.md`
and links what it finds under the consumer's `.agents/skills/dev/`
([agents.md — Skills](agents.md#skills)), so a skill reaches an adopter
with the pin that brings the tool, at the version the lock names.

A target that runs a process in its adopters — workflow jobs the
adopter's repo must call — lists `/workflows` among its files: each
`workflows/<file>.yml` under the repo root is the caller an adopter
commits, as the package's template. A consumer whose row says `carries:
:workflows` has `dev deps update` render each of them to its
`.github/workflows/<file>` under a marker line naming the package and
the locked version ([dependencies.md — Carried
workflows](dependencies.md#carried-workflows)). The template is copied,
never edited for a repo's fact: what differs per adopter is an input or
a `vars.*` variable the workflow reads. The repo's own callers stay under
`.github/workflows/`, outside the selection.

### rubygem

```yaml
targets:
  rspock:
    desc: The gem
    packager: rubygem
commands:
  deploy:
    commands:
      rubygems:
        targets: [rspock]
```

`packager: rubygem` declares the target a gem. Its gemspec is
`<root>/<name>.gemspec`, written by `dev deps update` and maintained by
it afterwards ([Gem mode](dependencies.md#gem-mode)); `gem build` runs in
`<root>/` of the stage, so a stage without that file is refused by name.
`packager: { rubygem: { … } }` takes three options:

| key | type | required | default | meaning |
|---|---|---|---|---|
| `name` | gem name | no | the target's name | The gem's name, when the gem is not called what the target is (`ast_transform` under target `ast-transform`). |
| `root` | directory, relative to the project root | no | `.` | The gem's directory: `.` for a single-gem repository, `gems/x` for one of several. The Gemfile stays at the project root; the gemspec lives in the gem's root. |
| `files` | list of patterns | no | the whole root | Which files of the root the gem ships, in the [`archive` packager's grammar](#archive): a bare path includes, `!` excludes, last match wins. Rendered into the gemspec as its `files`. |

The retired `gemspec:` option is refused naming these: the gemspec is no
longer found, it is derived.

The `.gem` is written fresh on each packaging — a release's hard link
keeps the bytes it attached — and the `rubygems` channel pushes it as it
is. The channel takes nothing else: declaring it over a target packaged
as an `archive` is a fault at load, with this packager as the fix
([Channels](lifecycle.md#channels)).

### The build script's environment

`builder:`, `run:` and `packager:` scripts read their parameters from the
environment, never from flags:

| Variable | Set when |
|---|---|
| `DEV_TARGET` | always |
| `DEV_PLATFORM`, `DEV_CONFIG` | the target declares that axis |
| `DEV_STAGE` | always; the stage — emptied and recreated before a `builder:` script runs (a previous build's files are never there to clear), as `dev build` left it for a `run:` or `packager:` script |
| `DEV_ARTIFACT` | `packager:` scripts only; the archive path **without** its extension |

Map dev's ids to the toolchain's switches in the script (`dev → Development`,
`win64 → Win64`), and fail loudly on a name it does not handle
(`*) exit 2`). An axis the target does not declare is unset, so `set -u`
catches a `case` over it. A `run:` command also gets the operator's
words after `--` as its arguments, each one word however it was quoted
(`dev run snappy-steam -- -ExecCmds="Automation RunTests Snappy"`), and
its exit status is `dev run`'s.

A script reaches a locked dependency through `dev deps path <target>`,
never through the store's layout: `$(dev deps path UnrealEngine)` for a
tree with one target, `$(dev deps path DepotDownloader-$DEV_PLATFORM)`
for the build's own platform ([Dependency targets](#dependency-targets)).

## Deploy channels

A **channel** is a destination artifacts ship to. Channels are children of
`commands: deploy:`; each becomes `dev deploy <channel>` with its own help
and completion. `deploy` itself has no `run:` and must have children.

```yaml
commands:
  deploy:
    commands:
      staging:
        desc: rsync to the gamebox
        targets: [cellbound-3d-server]
        run: ./bin/stage
        environment: host
      steam:
        desc: Steam depots
        targets: [cellbound-3d-steamworks-win64-release, cellbound-3d-server-linux64-release]
        steam:
          app: 480
          depots:
            cellbound-3d-steamworks-win64: 481
            cellbound-3d-server-linux64: 482
      ficsit:
        targets: [snappy-steam]
```

| key | type | required | default | conflicts / requires | meaning |
|---|---|---|---|---|---|
| `desc` | string | no | `(no description)` | — | One line. |
| `targets` | list of targets or patterns, the config named where the declaration has several | yes | — | within the release's targets when the project declares a release | The **accept set**: the shape of one shipment, one archive per target. `dev deploy <channel>` ships exactly these; nothing narrows or extends the set at the command line. `cellbound-3d-release` over two platforms is two archives; `cellbound-3d-win64` on a declaration with `dev` and `release` is refused with the names to pick. |
| `run` | string (shell command) | no | the lock's publisher of the channel's name | refused beside `<channel>:`; required when the lock contributes no publisher of that name | The channel's protocol as a script, run once per archive from the repo root. |
| `environment` | image name \| `host` | no | the project's default, as for a command | requires `run` | Where `run:` executes. |
| `<channel>:` | map (the publisher's options) | no | none | refused beside `run` | The lock publisher's options, under the channel's own name (`steam:` on the `steam` channel). What each publisher reads: [the channel contract](lifecycle.md#the-channel-contract). |

A channel cannot be named `help`, `status` or `releases`, and cannot have
`commands:`.

### Channels from the lock

Integrations with a publisher contribute one of their own name: `steam`
for a project pinning a Steam app, `egs` for one pinning Epic's
BuildPatchTool, `rubygems` for one declaring gems, `ghcr` for one pinning
an image, `ficsit` for an SML mod, `brew` for one pinning a formula from
a tap. A contributed publisher is a channel only once `deploy:` declares
it: a declared channel of the same name **without** `run:` binds to it
(`targets:` and options are the declaration's, the protocol the
integration's); one **with** `run:` is a script channel whatever the
lock holds. A publisher the lock contributes that no declaration names
is listed at the end of `dev help deploy` as available, and
`dev deploy <name>` refuses with the declaration it would take.

A declared channel with neither `run:` nor a matching publisher is bound
with a fault at load, as is one whose publisher takes another kind of
artifact than an accepted target's packager produces (`rubygems` over a
target packaged as an `archive`): `dev help deploy` names the cause on
the channel's Protocol line, `dev deploy <channel>` refuses with the fix,
and every other verb runs ([Channels](lifecycle.md#channels)).

One publisher is reached by the declaration itself, with no pin: `gh`
ships to the project's own GitHub releases, moving the series tag
`v<major>` and the latest designation ([gh](lifecycle.md#gh)). Declaring
a `gh` channel without `run:` is what contributes it; a project that
declares none has no `deploy gh`.

### The channel script's environment

| Variable | Meaning |
|---|---|
| `DEV_TARGET`, `DEV_PLATFORM`, `DEV_CONFIG` | the artifact's build, as for a `builder:` script |
| `DEV_ARTIFACT` | the archive **file** (with extension) |
| `DEV_CHANNEL` | the channel's name |
| `DEV_TRACK` | `testing` (from the store) or `live` (from a release) |
| `DEV_SCRATCH` | the channel's scratch directory, kept between deploys |
| `DEV_BUILD`, `DEV_BUILD_ID`, `DEV_ARCHIVE_SHA256`, `DEV_SHA` | from the artifact's manifest; `DEV_SHA` is `unknown` outside git |
| `DEV_DIRTY`, `DEV_PACKAGED_AT` | store artifacts only |
| `DEV_RELEASE_VERSION` | release archives only |
| `DEV_PEERS` | the stage holding the archive's placed peers (`<scratch>/peers/<build>/`, laid out as the runtime: `FactoryGame/Mods/<Mod>/`), only when a peer was placed ([The protocol](lifecycle.md#the-protocol)) |

The archive is read-only to the script; unpack or stage into `DEV_SCRATCH`.
A nonzero exit ends the deploy at that archive; earlier ones shipped.
Credentials come from `dev cred` or the script's own environment, never
from `dev.yml`.

## Release

`commands: release:` says what a release contains. Declaring it makes `dev
release <version>` exist.

```yaml
commands:
  release:
    desc: Cut a release
    targets: [cellbound-3d-release, cellbound-3d-server-linux64-release]
```

| key | type | required | default | conflicts / requires | meaning |
|---|---|---|---|---|---|
| `desc` | string | no | `(no description)` | — | One line. |
| `targets` | list of targets or patterns, the config named where the declaration has several | no | every target of every packageable declaration, allowed when each such declaration has at most one config | no `packager: none` target | What the release contains: `cellbound-3d-release` means both platforms at release config; `cellbound-3d-win64` spans two configs and is refused with the fully qualified names to pick. |
| `run`, `commands` | — | — | — | refused | A release declaration is not a command. |

What the verbs then do — `build`, `package`, `deploy`, `release`, where
each runs and what it leaves behind — is in [Lifecycle](lifecycle.md).

## Runner roles

`runner_roles:` names the roles `dev runner register --role <name>`
enrolls this repo's runners for. An entry is one of two shapes: a
declaration, which states the role here, or a reference, which borrows
another project's declaration of the same name.

```yaml
runner_roles:
  ue-farm:                      # declared here
    labels: [ue, gpu]
    confined: true
  agent:                        # referenced: ai-flow's agent role, as this repo's lane
    from: d3mlabs/ai-flow
```

A declaration:

| key | type | required | default | conflicts / requires | meaning |
|---|---|---|---|---|---|
| `labels` | list of strings | yes | — | — | The labels a slot of this role advertises; `runs-on` matches them. |
| `group` | string, or `{ name: <group>, visibility: selected \| all }` | no | none | requires `workflows` | The org runner group the role's slots join: a grouped role registers at its project's org, in this group, without any flag; `selected` unless said. Read for one release, with a notice: where a role's slots go is the fleet owner's, declared in the fleet repo's pools file ([plans#105](https://github.com/d3mlabs/plans/issues/105)). |
| `workflows` | list of paths under `.github/workflows/` | no | none | — | This project's own workflows the group placing the role's slots is pinned to, at `v<major>` of `VERSION` — the ref is derived, never typed. Stands without `group:`: a pool supplies the group. |
| `confined` | `true` \| `false` | no | `false` | — | Whether the role's work step runs as a separate non-admin identity rather than the enrolling user. That identity is `ai-agent` on every host; `register` converges it. See [Confined identities](runners.md#confined-identities). |

`job_identity:` is a retired key and is refused whatever its value,
naming `confined: true`: the confined identity is one name on every
host, so no declaration names it.

A reference:

| key | type | required | default | conflicts / requires | meaning |
|---|---|---|---|---|---|
| `from` | `owner/repo` | yes | — | every other key | The project whose `dev.yml` declares the role. The entry is an alias for the role's [address](runners.md#role-addresses) `<from>:<name>`: its `labels` and `confined:` are read from that repo's `dev.yml` at the series this repo's lock pins it at (`@v1` for a `gh` pin at 1.x — the tag this repo's workflows call), or at the project's own series tag (`v<major>` of the `VERSION` on its default branch) when the lock pins nothing from it. `dev runner register --role <name>` enrolls the role at this repo as its own lane, with no group; the org pool is declared and registered by its owner (`dev runner register --role <from>:<name>`, from any directory), and this repo's access to it is [`dev runner grant`](runners.md#dev-runner-grant), which reads the pool from this entry when it is the checkout's one reference. |

`from:` beside `labels`, `group`, `workflows` or `confined` is refused
naming the key: a referenced role borrows its shape as declared, so a key
beside `from:` would retype part of it. Drop `from:` to declare the role
here, or the key to reference it.

A project that publishes its roles as a **roles archive** (one `gh`
asset its fleet pins) writes one `<name>.yml` per declaration at the
archive's root, each holding the role's mapping exactly as it stands
under `runner_roles.<name>` here; a reference is not publishable. The
same grammar reads both ([Runners — the pinned form](runners.md#the-pinned-form)).

## dev.yml is read by older devs

Projects pin no dev version ([Configuration](configuration.md#dev-is-live-infrastructure)),
so a `dev.yml` is read by every dev a machine still runs: one written for
the latest release lands on a host whose dev has not upgraded yet, and
dev's own checkout is read by the installed dev before the checkout's code
runs ([CLI](cli.md#inside-devs-own-checkout-dev-is-the-checkout)). `dev up`
is the command that upgrades dev and installs the lock, so a `dev.yml` an
older dev cannot fully read must still `dev up`.

The half of `dev.yml` that grows a grammar is `targets:`, with the
channels and release contents derived from it. A `targets:` block this
dev cannot read — a key it does not know, a packager option it predates —
does not fail the load. The verbs the block implies exist and refuse:
`build`, `run` and `package` always, `deploy` and `release` when `commands:`
declares them, each with the key named and the two fixes (upgrade dev, or
fix the declaration). `dev help` lists them as refused; every other
command runs. The rules that need only the block's presence hold as
before: `deploy` and `release` leave the command tree, `commands: build:`
is refused at load. `dev runner register` for a role anchored to the
project's channels refuses too, since the channels derive from what could
not be read. So does `dev deps update`: the Gemfile and the gemspecs are
written from the targets ([dependencies.md — Gem
mode](dependencies.md#gem-mode)), and a render over targets it could not
read would leave a gem repository's Gemfile without its gem. `dev up`
installs the lock as it stands.

Everything outside `targets:` — `name`, `engine`, `commands`,
`runner_roles` — is read at load as before; a key an older dev does not
know on a command is ignored, as it always was, and a retired key is
refused with its replacement.
