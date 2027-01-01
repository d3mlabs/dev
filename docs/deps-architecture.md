# Dependency architecture

How `dev` turns `dependencies.rb` declarations into installed, pinned,
integrity-checked dependencies. This is the reference the `lib/dev/deps`
code comments point at: the ontology, who owns which decision, how a
dependency's targets are named, locked, selected and reached, how
integrity works per ecosystem, and what to build when adding a new one.

## Ontology

Six ideas, kept strictly apart. Each has one class, and no class plays
two roles. The pin's own decomposition — fact, placement, admission, and
the published pin as its serialisation at a release boundary — is
[ADR-0016](DECISIONS.md#adr-0016--a-pin-is-a-model-fact-placement-admission-the-wire-is-a-serialisation-of-it).

| Concept | Class | What it is |
| --- | --- | --- |
| Identity | `PackageId` | Which package: `integration` + `name`, and nothing else. A value, the key everything pairs on — the lock nests pins under it, a merge replaces by it, drift pairs a declaration with its pin by it, the Resolver resolves each identity once and refuses disagreeing asks for one. Both sides answer it: `ScopedDeclaration#id`, `Dependency#id`. Version is deliberately not identity: two versions of one package are related candidates in one universe, never two packages — keeping selection (semver, ranges) possible over them. |
| Address | `PackageAddress` | Where a package is read from: its `PackageId` at the `coordinate` the declaration names, where the channel has one; registry-backed channels have none. What crosses the repository seam — `find(address)`, and `address_of(pin)` reading it back from a pin `find` minted. The coordinate is not identity: one package declared at two coordinates is a conflict the Resolver refuses, never two packages. |
| Coordinate | `Coordinate` — one of `TapName`, `RepoSlug`, `GitRemote`, `Url`, `ImageRef`, `SteamBranch` | Where a declaration's universe lives within its channel, as a value of the channel's kind with the fields the channel reads: a brew tap, a GitHub `owner/repo`, a git remote, a download URL, an image floor at its tag, a Steam app on its branch. The DSL constructs it from a row's arguments (`ImageRef.parse` is the one parse, of `from:`); the channel's repository casts it to its kind in `find` and rebuilds it from a pin's metadata in `address_of`. Nothing generic reads one, and none has a spelling: the manifest's is DSL input, the lock's is the pin's decomposed metadata. |
| Universe | `Package` → `PackageVersion` | What exists: every version a repository reports, each carrying facts — `platforms`, `digest`, `artifacts` (the published bytes per platform — fetched by dev, or by the tool with dev recording them), `targets` (each artifact's name in dev's target grammar, where the publisher's variants are dev targets), `declarations` (its declared-deps claim), and `metadata` (ecosystem facts) — and the package's `heads` (`SeriesHead`: per series, the version the store's pointer names) where the store keeps pointers. Facts are unconditional: nothing in a universe depends on who asked. |
| Dependency target | `DependencyTarget` | One of a dependency's published variants, named as dev.yml names its own targets: `<dependency>[-<role>][-<platform>]` (`SML-win64`, `SML-server-linux64`, `SatisfactoryServer-linux64`). What a pin's `targets:` block is keyed by and what a verb names. The forge's spelling of the same variant (`FicsitTarget`'s `LinuxServer`, steamcmd's `linux`) is the integration's, mapped in one table it owns and read both ways; nothing outside the integration sees it. |
| Declaration | `Declaration` | The shared atom: name + integration + `requirement` + `options` + optional `coordinate` + optional `revision` address. The requirement is a `Requirement` — what is asked of the package's versions, in dev's one language (`Any` when nothing is asked); the options are the integration's own vocabulary beside it (a gem's `require:`, a pip `host:`). A revision is a direct address into an ecosystem's continuous space (a git commit SHA, an exact Xcode version) that forgoes resolution entirely — declaring one beside a requirement or options is a loud error. Stated by whoever authored the thing — a project's `dependencies.rb` row or an upstream manifest — and context-free by type: where/when *you* install is not part of what is declared about a package. |
| Requirement | `Requirement` | The one language every declaration speaks: `Any`, `Exact(v)`, `Caret(v)`, `Tilde(v)` or `Bounds([op, v]…)`, parsed from semver range syntax (`"4.0.1"`, `"^1.2"`, `"~18"`, `">=2 <3"`). `^v` and `~v` are defined once over semver's version shape (`SemverVersion`), for every channel; bundler's `~>` is refused naming the semver spelling. The version inside a comparator is kept as written; what it means is the channel's. |
| Scoped declaration | `ScopedDeclaration` | A `Declaration` married to the context it resolves under: a `Scope` (`group`, `environment`, `env` — inherited down the walk as one unit) plus the per-row axes that deliberately don't inherit (`targets` — the published `DependencyTarget`s the row narrows the pin to, empty meaning every one; `materialization` — install instructions like asset globs; `carries` — the `Carry` values the row acknowledges bringing out of the package's tree, `Workflows` alone today, empty meaning nothing). What the DSL produces and the Resolver consumes. Composition, not a subclass: a scoped declaration must never pass where a context-free `Declaration` is expected. |
| Dependency target selection | `DependencyTargetSelection` | Which of a pin's locked targets one install fetches: the platforms a platform-bound target is fetched for — the one the installing side executes (the host's OS; inside a container, the image's, as `EnvironmentImage#executes?` answers) and the ones the ask's dev.yml targets build for (`Demand#platforms`: the named targets' and the targets they build on, or every declared target's when nothing was named). A target with no platform is fetched everywhere. Composed by `Cli::LockInstaller` where the machine's axes are read, handed through the Registry to the integrations whose pins lock several targets (`FicsitIntegration`), which read it against each `DependencyTarget` and note what they leave in the lock. The lock itself is universal: every target is in it with its hash, on every machine. |
| Ficsit peer | `FicsitPeer` | A ficsit-published mod a plugin is built against — compiled against, deployed beside, never bundled — as the `ficsit` publisher declares it in the uploaded `.uplugin`: the mod's reference and the caret range over the version the lock holds (`SML ^3.11.1`). Derived from the ficsit pins the shipments export (`Deps::PublishedPin`), each mod once, two versions of one mod refused; the pins of every other integration are no peer. `PluginDescriptor` is the `.uplugin` the peers are declared in: the engine's `Plugins` references, a referenced mod given the range, an unreferenced one added enabled, the rest left as the project wrote it — written to the merged zip's laid-out copies only, the archives untouched. What SMR reads back as the version's `dependencies`, so a consumer's `find` sees what the upstream's lock said. |
| Runtime | `Lifecycle::Runtime` — `SteamRuntime` | What a pin of an integration materialises that a build runs in: a game root on this host and the platform it executes. The depot pin's install under its store tree, for the platform its one target names (`SteamIntegration.platform_of`, the one fact the install's steamcmd spelling and the runtime read). Contributed by the entry's `runtime:`; `dev run` looks for one among a target's closure and places the target's peers into it (`Lifecycle::RuntimePeers`). |
| Peer layout | `Lifecycle::PeerLayout` — `FicsitPeerLayout` | Where a pin of an integration lives in a runtime's root and which of its targets a bare destination takes, for the **placed** form of a peer (the declared form is `FicsitPeer`, above): a ficsit mod at `FactoryGame/Mods/<ModReference>/`, the mod manager's layout; the pin's one target for a runtime's platform, or the target a stage's own Alpakit archive was cooked for; the content-cached zip extracted there. Reads the lock only for the facts the integration owns about the exported pin — the hash the placement is idempotent on and the cache key — and refuses an export the lock does not pin or pins at another version. Contributed by the entry's `peer_layout:`; `Lifecycle::PeerPlacement` asks it per export. |
| Pin | `Dependency` | What was chosen: exact version, integrity hash, the integration's facts as its metadata. What the lock holds and integrations install. Answers its `id` (its identity in the lock), its `placement` (where it is held) and its `admissions` (why the lock holds it). |
| Placement | `Placement` | Where a pin is held: its `group`, the environments holding it (nil for a universal pin, the union over the rows that declare it) and the `env` axis it was minted under. A value: `held_in?(environment)` is whether an install there places the pin; `scope` is the `Scope` the pin was minted under. The Resolver stamps it (`with_env` from the row's scope at mint, `held_by` once the walk is complete); the Installer and `Lockfile#installable` filter on it. It knows nothing of the lock's spelling of it; `LockEntry` does. |
| Published pin | `PublishedPin` | A pin as it crosses a release boundary: the package at the address the upstream read it from, the version it locked (nil for a cask), the targets its pin locks, and the pin's facts (`source`, digest, metadata less what the consumer's walk restates). What `Lifecycle::ExportedPins` builds from the lock and `Manifest::Release` nests under each archive's `exports`, `carries` and `deps`; what `GhRepository` reads back, each as the `Edge` it stands for (`PublishedPin#edge`: an exact ask minted from the carried facts; an exact ask of the universe for a coordinate written before pins crossed with facts; any, for a versionless one). Owns its wire form. |
| Integration kind | `IntegrationKind` | What an integration's pins are to dev's policies, stated once on its `Registry::Entry` — sealed: `Interpreter`, `UnderInterpreter(interpreter)`, `Image`, `Package`. The interpreters install first in a re-lock; a closure consuming tools under an interpreter must pin it; packages export and nothing else does. The cask's versionless regime is not a kind: its universe mints no version, and the pin says so. |
| Admission | `Admission` | Why the lock holds a pin no row names — sealed: `ByNeed(integration)`, an integration's own manifest needs it; `ByEdge(admitter)`, a package's declared edges admitted it (a dev-released upstream's export, a mod's dependency). A row's own pin has none. Written by the Resolver's walk; read by the Installer (a need is the edge it orders batches by) and by the merge (what still asks for the pin). They know nothing of the lock's spelling of them; `LockEntry` does. |
| Lock entry | `LockEntry` | One pin's entry in `deps.lock`, written and read: the only place the lock's spelling of a pin appears. The pin's slots (`group`; `version`, `hash`, `source` where the pin has them), then the integration's facts, then where it is held (`env`; `environments` as `host` and `image` lists), then why the lock holds it (`needed_by`, `admitted_by`) — each line only where the pin has something to say. Exhaustive over `Admission` and `Environment`, so a new variant does not typecheck until the lock says how it is spelled. A stateless serializer, handed to `LockfileStore` and to the lifecycle objects that move a carried pin across a release boundary (`ExportedPins` writes its lines; `IntegrationNeeds` reads them back). |
| Lock | `Lockfile` | The pins a resolution produced, and nothing else: a value, equal to any lock with the same pins, answering what a consumer asks of a lock (`of`, `images`, `pin`, `unkeepable`, `installable`). It records nothing about the manifest it was resolved from. `LockfileStore` is the file: it reads and writes `deps.lock` and nothing else. `LockfileService` is the domain service over the lock: it writes the lock from the manifest's declarations (`lock`, `lock_all`) and reads it against them (`drift`); `PinService` is the one reading of a pin against a declaration — same package at the same coordinate (the pin's repository's `address_of` against `ScopedDeclaration#address`), same scope, a version still asked for — with nothing per channel in it. `DependencyManifestStore` is the manifest file, read into its declarations. |

Supporting types: `Artifact` (one downloadable file with an optional
published digest), `Scope` (the walk-inherited context a pin is minted under; the pin's
`Placement` records it), and `Declarations` — a sealed sum type for a
version's declared-deps claim: `Resolved([Declaration…])` (facts dev can
walk; `Resolved([])` affirmatively requires nothing), `Published(reader)`
(facts dev can walk, published beside the version — a dev-released
upstream's `release.json` — and read when the version is picked) or
`ToolOwned` (the ecosystem's tool owns a closure dev never sees). A bare
array could not keep the first and last apart.

```mermaid
flowchart LR
  subgraph intent [Intent]
    Scoped["ScopedDeclaration"] --> ScopeObj["Scope<br/>group, host, env"]
  end
  subgraph universe [Universe]
    PackageId --> PackageAddress --> Package --> PackageVersion
    PackageVersion --> Artifact
    PackageVersion -->|"#declarations"| DeclADT["Declarations<br/>Resolved | Published | ToolOwned"]
  end
  subgraph outcome [Pin]
    Dep["Dependency"] --> Lockfile
  end
  Scoped --> Atom["Declaration<br/>name, integration, requirement, options"]
  DeclADT -->|Resolved| Atom
  Scoped -->|Resolver| Dep
  Atom -.->|"walk marries with parent's Scope"| Scoped
```

## Layers and their one question

| Layer | Class(es) | The one question it answers | Never does |
| --- | --- | --- | --- |
| Repository | `Repository#find(address) -> Package`, `Repository#at(address, revision) -> PackageVersion`, `Repository#address_of(pin) -> PackageAddress` | "What published versions of this package exist, and what are their facts?" (`find`) / "Lift this address into a version" (`at`) / "Where was this pin read from?" (`address_of`, the inverse of `find`, read back from what `find` stamped, as the channel's `Coordinate` kind — a tap, a repo, a floor at its tag, an app on its branch) | Evaluate requirements; choose among candidates; see install instructions |
| Scheme | `VersionScheme#supports?/#satisfies?/#sort/#refusal` | "Which forms of the requirement language can this channel evaluate, does this version satisfy this requirement, and how do versions order?" | Talk to the network; know about declarations |
| Locker | `Locker#lock(declarations, floating:, lockfile:)` | "Given this whole declaration set, make the ecosystem tool solve it, moving the floating names and reading the interpreter from the lock" | Read the result (that's the repository's find) |
| Resolver | `Resolver#resolve(declarations) -> [Dependency]` | "Which version do we pin, and what transitives follow?" | Fetch bytes; know how an ecosystem orders versions |
| Integration | `Integration#install_all`, `Integration#lock(lockfile)` | "How do these pins become installed software on this machine?" — fetch, verify, place (unpacking an archive is placing) — and "what does this integration say about the lock being written?" (the image integration stamps each image pin's digest; every other integration says nothing) | Resolve versions; transform the fetched bytes (a recipe over a tree is a dev.yml `builder:` target's) |
| Path | `Accessor#path(operand, integration:)` | "Which locked target does this name, and where is its artifact on this machine?" — the operand a target in dev's grammar, admitted across every pin the verb answers under the one-value rule ([Naming a locked target](#naming-a-locked-target-dev-deps-path)) | Resolve; install; read the manifest |
| Lock entry | `LockEntry#write/#read` | "How does the lock spell this pin; which pin does this entry spell?" | Know the file; know a declaration |
| Lock store | `LockfileStore#read/#write` | "What does `deps.lock` say, and write this lock to it" | Know what a declaration is; spell a pin |
| Lock service | `LockfileService#lock/#lock_all/#drift` | "Write the lock these declarations ask for, over the lock there is; does the lock answer the manifest?" | Resolve versions; record anything about the manifest in the lock |
| Carried workflows | `CarriedWorkflows#render(declarations, lockfile)` | "Which workflow files do the manifest's carrying rows (`carries: :workflows`) bring into this repo, at the versions the lock pins?" — each file under the package's tree's `workflows/` rendered to `.github/workflows/` as a `Lifecycle::CarriedWorkflow`, the tree installed through its integration first when the store lacks it; a row whose integration places no tree is `CarriesNoTreeError`, a tree without `workflows/` is `NoWorkflowsCarriedError` | Edit a template for a repo's fact; render for a pin no direct row carries; write the lock |
| Install stamp | `InstallStamp#current?/#record!` | "Is the lock what this machine last installed?" | Read the manifest; know what a pin is |

The registry (`Registry::INTEGRATIONS`) is the single wiring table: one
`Entry` per integration symbol declaring its repository, optional scheme
(nil for integrations whose address is the whole ask — url, egs, xcode, wwise, image), optional
locker, optional integration, optional `install_alias` (url installs
through cmake's integration *instance*, so their shared batch artifact
`deps.cmake` is written once, whole), optional `publisher` — the
integration's write side, a `Lifecycle::Publisher` class the lifecycle's
`deploy` gets as a channel of the entry's name in every project whose
lock reaches the entry ([dev#422](https://github.com/d3mlabs/dev/issues/422);
`Registry.publishers` builds the instances, `publisher_needs` names
their constructor kwargs as `integration_needs` does; `ficsit`'s is its
own `FicsitRepository`, which both resolves and publishes over one
`FicsitClient` — [dev#427](https://github.com/d3mlabs/dev/issues/427)) —
scope, and its `kind` (`IntegrationKind`, sealed): what the entry's pins
are to dev's policies — an `Interpreter` (ruby, python), a tool
`UnderInterpreter(interpreter)` (bundler under ruby, pip under python),
an `Image`, or a `Package` (the default). `Registry.kinds` is that table
by symbol, and the one place the classification is stated: the
`LockfileService` installs the interpreters first, the `Closure` refuses
a group of tools under an interpreter no group of the closure pins, and
`ExportedPins` exports packages and nothing else — each reading the
table it was constructed with.
Consistency tests fail
the build if a `*_repository.rb`, `*_integration.rb`, `*_scheme.rb`, or
`*_locker.rb` class exists without a registry entry.

## Discrete and continuous: the two repository operations

Every ecosystem's version space splits in two, and each half gets its own
operation:

- **Discrete** — the published universe: gh releases and tags, git refs,
  brew formula-spec families, steam branch tips, pip releases.
  Enumerable, so `find(id)` reports all of it with facts, and requirements
  select over it. `find` is the I/O operation; for degenerate universes
  the query *is* the observation — url downloads and hashes the artifact
  (an observable-now singleton), cask checks nothing because the name's
  presence is the whole fact.
- **Continuous** — the space between published versions: any reachable
  git commit SHA, any exact Xcode version. Never enumerated — no query
  lists reachable SHAs at any cost. A declaration addresses it with a
  `revision`, and `at(id, revision)` lifts that address into a
  `PackageVersion` — **pure, no I/O, ever**. The address is trusted at
  resolve time and dereferenced/verified at install, the same
  pin-as-assertion semantics a steam `buildid:` has. No scheme runs over
  the result and no selection happens: by pinning a revision the author
  foreran resolution (and with it, any future diamond-dependency
  reconciliation — a revision is exact by definition).

Overriding `at` *is* the declaration that an integration has a continuous
space (cmake/git and gh commits, xcode and wwise versions); the base class
refuses with `NoAddressableSpaceError` and the Resolver lets that refusal
propagate. There is no registry flag to drift out of sync.

Revisions are deliberately *not* standardized the way requirements are: a
requirement is a predicate dev must evaluate, so it is in dev's language;
a revision is an opaque address dev only forwards, spelled in the
ecosystem's canonical form and validated at the DSL boundary (a cmake
`commit:` and a gh `sha:` must be a full 40-hex SHA).

## The resolve pipeline

`dev deps update` runs:

1. **Lock** — `LockfileService#lock(declarations, within:)` is the one
   verb: the declarations to re-resolve, within the manifest's whole set.
   `dev deps update` gives all within all (`lock_all`, after each
   repository's `refresh!` — `brew update` — so "today" is the clock's);
   `dev deps update <name>…` gives the named within all. First the
   interpreters among the declarations given (`ruby`, `python`) are
   resolved and installed, merged over the lock on disk, so the lockers
   that follow run under the Ruby the lock is about to pin (a fresh
   checkout has no `.shadowenv.d` yet; wrapping alone would still solve
   under the ambient Ruby). Then each integration with a registered
   `Locker` runs over that integration's declarations, told which are
   floating and given the merged lock. Today that is bundler only:
   `BundlerLocker` writes the Gemfile — its `ruby` line is the lock's
   `ruby` pin — and runs `bundle lock` through the `ShadowenvExec` seam,
   `--update` when every gem floats, `--update <gem>…` for some, neither
   for none, producing `Gemfile.lock`. After this step, tool-solved
   universes are materialized on disk.
2. **Resolve** — the `Resolver`, per declaration:
   - rejects declaration sets where one package (integration + name)
     carries disagreeing requirements, options, coordinates, revisions, or
     materializations (axes — group/targets/host/env — may differ; the
     same name under two integrations is two packages, free to differ);
   - if the declaration carries a `revision`, dispatches to
     `at(id, revision)` and mints the pin from the lifted version
     directly — no universe query, no scheme, no selection (the author
     foreran resolution); integrations without a continuous space refuse
     loudly (`NoAddressableSpaceError`);
   - otherwise asks `find(address)` with the declaration's `PackageAddress`
     (its `PackageId` at the declared `coordinate`) — address in, universe out; nothing
     version-shaped crosses this seam. This is the walk's one I/O; the
     repository's failure (a registry refusing the host's token, a
     network down, no such package) propagates, and the lock on disk is
     left as it was;
   - holds the requirement to the channel's contract before any I/O:
     a form the scheme does not support (`supports?` — a range on a
     cask or a Steam branch) is an `UnsupportedRequirementError` naming
     what the channel takes (`supported`); a scheme-less integration
     (url, egs, xcode, wwise, image) takes only `Any` and no options.
     Once the universe is read the scheme gets a second say
     (`refusal`): a brew family with one version has no range to pick
     among, and says which version it has;
   - filters the reported versions through the integration's scheme
     (`satisfies?`, fact-aware: a git scheme reads the version's `ref`
     fact), treating scheme-unparseable universe versions as
     non-candidates, and drops versions that don't publish every target
     the declaring rows name (`targets:`, unioned per package — a row
     naming none widens the union to every published target); none left
     is a `NoSatisfyingVersionError` naming what each version publishes;
   - lets `SelectionRule.choose` pick: where the universe reports
     series heads (`Package#heads`: a gh repo's `v1` tag at a release's
     commit) a range's candidates are gated to the releases at or before
     their series' head (`VersionScheme#series_of` names a version's
     series; an exact ask is not gated), then the highest admitted
     (`sort`) is the pick, so a lock and a workflow on `@v1` read one
     pointer whatever the range's spelling; nothing admitted is the
     resolver's `NoSatisfyingVersionError` naming the releases passed
     over and the `tag:` that reaches one. The rule rides the pin as its
     `rule` and accounts for itself in the lock report (`explanation`: a
     head always, the greatest only beside heads, each with the releases
     passed over), never in the lock — mints the
     `Dependency` from that version's facts merged with the declaration's
     `materialization` (install instructions meet version facts exactly
     here — a url dep's `version_label` is promoted into the pin's
     version slot when the universe reports none), projects the version's
     artifacts into the pin's install facts — a version publishing named
     platforms gets a block of them: `targets`, keyed by
     `DependencyTarget` names, when the version names its variants as dev
     targets (`PackageVersion#targets`), over the targets the rows name,
     else over *every* target the version publishes (unspecified is
     universal and `targets:` narrows, as a row outside every environment
     block is held everywhere); or
     `platforms`, keyed by the publisher's own names, over every one
     (brew bottles: the lock describes the universe, not the machine that
     wrote it); a version without named platforms takes the version
     digest as the pin's hash — and places the pin under the
     declaration's `Scope` (its group and env; the environments holding
     it are stamped once the walk is complete);
   - cases on the chosen version's `declarations` claim: a `Resolved`
     claim's declarations are queued as synthetic `ScopedDeclaration`s
     inheriting the parent's `Scope` as one unit (each already carries
     the integration its repository stamped — the resolved set is keyed
     by `PackageId`); a `Published` claim is read first — the one
     fetch, for the version picked — and walked the same; a `ToolOwned`
     claim has nothing to walk. Each edge's package is recorded as
     admitted by the declaration's, whichever path reached it first;
   - queues the declaration's *integration's* needs — the pins of its
     tooling group in dev's own lock (see [Integration
     tooling](#integration-tooling)) — under the declaration's `Scope`
     (`Scope#under`: the user's group and environment narrowed by where
     dev's lock holds the pin), recording the need as admitted by the
     integration (`Admission::ByNeed`). A need is minted from the carried pin when its turn
     comes — version, source, integrity and facts as dev locked them, no
     universe asked — unless the project declares the same package
     itself, in which case the project's row resolves as any other and
     the need only adds an admission. A need's integration's needs queue in
     turn. Admissions are stamped last, sorted (needs by integration, then
     edges by package identity), so the lock reads the same whichever
     order the walk ran.
3. **Merge** — the resolved pins replace the lock's by identity
   (integration, name), in place; a pin the lock did not have is appended;
   every other pin the manifest still asks for — declared by identity,
   or holding an admission the manifest stands behind (a need of an
   integration it declares through, an edge of a package it declares) —
   stays verbatim,
   whatever its declaration now says; a pin nothing asks for is dropped,
   as is one admitted only by rows this lock moved whose resolution no
   longer names it. A re-resolved pin whose facts are the lock's (version,
   hash, group, metadata but `tap_commit`) keeps the lock's provenance
   (`source`, `tap_commit`), so an update that moves nothing changes no
   lock line
   (ADR-0005). The outcome is the lock written and the lock it replaced;
   the moves between them — added, moved, dropped, each with the rule that
   chose its version where one did — are what the command reports. Only
   the Resolver sees the universe and only the lock service sees the
   previous lock. Last, each integration has its say in the lock
   (`Integration#lock`): the image integration stamps each image pin with
   the digest this dev computes for its Dockerfile.
4. **Write** — every pin goes to `deps.lock`, whatever its group
   (ADR-0011), nested by integration (`brew:` → `zlib:` → attrs) so the
   on-disk key carries the same (integration, name) identity the resolver
   keys on; a pin's environments and env are attributes beside its version.
5. **Render** — the workflow files the manifest's carrying rows bring in
   (`carries: :workflows`, [dependencies.md — Carried
   workflows](dependencies.md#carried-workflows)) are rendered beside the
   lock, from each carrying pin's tree in the store at the version just
   written (`CarriedWorkflows`): a tree the store lacks is installed
   through its integration first, as the interpreters were, since a lock
   is metadata-only and the template is the tree's bytes. Every carrying
   row of the manifest is rendered, not only the ones this lock moved, so
   a copy behind the render is brought up whichever row moved. The lock
   is written before the render: a refusal here leaves a current lock.

`dev deps install` reads the lockfile and hands each integration its pins,
one batch per integration instance, in the order the lock's graph
dictates: the host prerequisite's batch (brew — `host_prerequisite?`)
before every other, and a pin's batch before each integration a `ByNeed`
admission of it names, when that integration has a batch in the install.
Ties keep lock order. A cycle is refused (`DependencyCycleError`) before
anything is attempted; a group name orders nothing. No resolution happens
at install time.

### Resolution flow (`dev deps update`)

```mermaid
sequenceDiagram
    participant cmd as update_deps_command
    participant lkr as BundlerLocker
    participant bundler as bundler CLI
    participant res as Resolver
    participant rep as Repository (per integration)
    participant backing as Backing service
    participant sch as VersionScheme (per integration)
    participant svc as Cli::DependencyService
    participant lock as LockfileService
    participant store as LockfileStore
    participant integ as Integration (per type)

    Note over cmd: bare is lock_all; names are lock(names); no dependencies.rb is nothing to lock
    cmd->>svc: lock_all / lock(names)
    Note over svc: DependencyManifestStore reads dependencies.rb into ScopedDeclaration[]; a name it does not declare is refused
    svc->>lock: lock_all(declarations) / lock(named, within: declarations)
    Note over lock: lock_all first asks each declaration's repository to refresh! (brew update; a failure is noted, resolution goes on)
    lock->>store: read deps.lock
    lock->>res: resolve(the ruby / python declarations given)
    Note over lock: merge over the previous lock; install the interpreter pins the run asks for through their integrations, before any locker runs
    lock->>lkr: lock(bundler declarations, floating: the names given, lockfile: the merged lock)
    lkr->>lkr: write Gemfile from declarations, ruby from the lock's ruby pin
    lkr->>bundler: shadowenv exec -- bundle lock [--update [gem...]]
    bundler-->>lkr: Gemfile.lock written (or LockError)
    Note over res: IntegrationNeeds reads dev's own deps.lock - the pins of each integration's tooling group are the needs table
    lock->>res: resolve(the declarations given)
    Note over res: reject disagreeing requirements per (integration, name) - ConflictingDeclarationError
    loop until queue empty (declared + transitive + needs)
        alt declaration is an integration's need (carried from dev's lock)
            Note over res: no repository, no scheme — mint the pin from the carried version
        else declaration carries a revision (continuous space)
            res->>rep: at(PackageAddress, revision)
            Note over rep: pure lift, no I/O — the address is trusted now, verified at install
            rep-->>res: PackageVersion
            Note over res: no scheme, no selection — mint the pin directly
        else requirement over the published universe (discrete space)
            res->>sch: supports?(requirement) — refuse an unsupported form before any I/O
            res->>rep: find(PackageAddress)
            rep->>backing: query universe (registry API / Gemfile.lock / ls-remote / GraphQL)
            backing-->>rep: raw versions, platforms, declared deps, digests
            Note over rep: translate upstream requirements into dev's language, stamp its integration, state its Declarations claim (Resolved | Published | ToolOwned)
            rep-->>res: Package (PackageVersion facts) — or a failure (token refused, network down), which propagates and leaves deps.lock as it was
            res->>sch: refusal(name, requirement, versions), then satisfies?(version, requirement) each, then sort
            sch-->>res: ordered satisfying candidates
            Note over res: drop versions missing a named target, pick max (NoSatisfyingVersionError if none), mint the Dependency pin into the PackageId-keyed resolved set — version facts + declaration materialization + artifact projection + Scope
        end
        opt claim is Resolved
            Note over res: queue its Declarations as ScopedDeclarations under the parent's Scope
        end
        opt the declaration's integration has needs
            Note over res: queue each tooling pin under the declaration's Scope (Scope#under), carried unless the project asks for the package itself; record the admission (ByNeed)
        end
    end
    Note over res: stamp each pin's admissions (ByNeed, ByEdge), sorted
    res-->>lock: Dependency pins
    Note over lock: merge - a resolved pin replaces the lock's by identity (keeping the lock's provenance when its facts did not change), a new one is appended, a pin the manifest still asks for stays verbatim, a pin nothing asks for is dropped
    lock->>integ: lock(Lockfile) each - the image integration stamps each image pin with the digest this dev computes for it
    lock->>store: write(Lockfile)
    Note over store: writes deps.lock, nested by integration; an empty lock removes the file
    lock-->>cmd: Outcome (lockfile, previous)
    Note over cmd: report each move - added, moved, dropped - with the rule that chose it; then whether the lockfiles changed
```

### Install flow (`dev deps install`)

```mermaid
sequenceDiagram
    participant guard as Cli::DependencyService
    participant lock as LockfileService
    participant store as LockfileStore
    participant stamp as InstallStamp
    participant up as install command
    participant inst as Installer
    participant integ as Integration (per type)
    participant tool as Backing tool

    Note over guard: before every command that is not itself the remediation
    guard->>lock: drift(declarations)
    lock-->>guard: Drift (unanswered declarations, orphan pins)
    guard->>stamp: current?
    Note over guard: a lock that no longer answers the manifest, or one this machine has not installed, is a warning (an error in CI) naming the verb that fixes it
    up->>store: read
    store-->>up: Lockfile
    up->>inst: install(env:, environment:, selection:)
    Note over inst: Lockfile#installable - filter by env, the installing environment and the Selection; batch per integration, order by the graph - host prerequisite (brew) first, then a pin's batch before each integration in its needed_by; cycle refused
    inst->>integ: install_all(pins)
    Note over integ: a pin locking several targets fetches the ones its DependencyTargetSelection selects - the side's executing platform and the ask's targets' platforms - and notes the rest
    integ->>tool: shadowenv exec -- bundle install / brew / pip / steamcmd ...
    tool-->>integ: installed (typed InstallError on failure)
    up->>stamp: record!
```

The repositories never appear in the install flow: pins are read from the
lockfiles, and each Integration drives its backing tool. The Locker never
appears inside the resolution loop: it runs once, before, sequenced by the
lock service.

A gem with a native extension is compiled by the compiler the project
Ruby's RbConfig names, resolved on PATH — `gcc` on Linux, which Linuxbrew
installs only as `gcc-<major>`. `BundlerIntegration` runs `bundle install`
with `CompilerShims` on PATH: on a Linux machine with a brew prefix, a
directory in the store (`~/.dev/shims/gcc/<keg version>`) where `gcc`,
`g++`, `cc`, `c++` and `cpp` link to the prefix's newest GCC keg, so the
extension links against brew's glibc as the Ruby was. Elsewhere — macOS,
a Linux without brew, a Linuxbrew without a GCC keg — the shims add
nothing.

### Activation

Installing puts bytes on the host; *activation* puts the locked ones on
the project's PATH and environment, through `.shadowenv.d/` files the
integrations write at the end of `install_all` and `shadowenv` applies
inside the project. It is a uniform integration capability, not a property
of a channel (ADR-0010): `BrewIntegration` prepends the locked keg's
`Cellar/<formula>/<keg>/bin` (`515_brew.lisp`) — whichever keg brew has
linked, and alongside any other project's choice; `GhIntegration` prepends
a published tree's `bin/` when it has one (`515_gh.lisp`);
`XcodeIntegration` sets `DEVELOPER_DIR` (`520_xcode.lisp`); a locked
interpreter gets its language activation right after its keg's PATH
activation — `BrewIntegration` hands the `:ruby` keg to
`ShadowenvRuby.activate!` (`510_ruby.lisp`: `RUBY_ROOT`; `GEM_HOME` is
the project's gem home, a store workdir keyed by project, side and keg —
`ShadowenvRuby.gem_home_key` being the one place that is decided — with
the keg's own gem dir behind it on `GEM_PATH`; `.ruby-version`) and the
`:python` keg to `ShadowenvPython.activate!`
(this side's venv in the store, keyed by project, side and keg —
`ShadowenvPython.venv_key` being the one place that is decided, presence
its proof — built on the keg and pinned to it: created without pip, its
interpreter links and pyvenv.cfg `home` then pointed at the keg, pip
bootstrapped through them, so brew's opt link is read at no step; the project reaches
it through the link `ShadowenvPython.venv_path` names, `.venv` on the host
and `.venv-container` inside the build container — and `540_python.lisp`,
which activates the store path). `ShadowenvPath`
renders the PATH files: a `provide` record names the activated set, the
file is rewritten only when the set changed, and an integration that
knows no project (an image bootstrap, a test) activates nothing.
`ShadowenvFile` writes every activation file into this side's
`.shadowenv.d/` and trusts it; which directory that is, `ProjectShadowenv`
decides — the project root's on the host, the one nested under
`.shadowenv.d-container/` inside the container, where `shadowenv exec
--dir` is pointed — so the two sides write the same filenames into two
directories and neither rewrites the other's file. `dev deps path` stays the answer for a script
that needs the absolute path rather than PATH.

## Dependency targets

A dependency's published variants are its targets, one `DependencyTarget`
each: `dependency`, an optional `role`, an optional `Lifecycle::Platform`,
spelled `<dependency>[-<role>][-<platform>]`. `DependencyTarget.parse(name,
dependency:)` is the one reading of a name — the first segment must be the
dependency's (`NotOfDependencyError`), the last is the platform when it is
one of dev's platform ids, whatever stands between is the role — and
every boundary a name crosses goes through it: a row's `targets:` at
manifest load, a pin's `targets:` block keys, a `dev deps path` operand.
A dependency with one universal artifact has the one target
`DependencyTarget.new(dependency:)`, named by the dependency alone.

The grammar is read in four places, each owning one question:

| Where | Class | The question |
| --- | --- | --- |
| Manifest | `GroupDSL` → `ScopedDeclaration#targets` | Which published targets does this row narrow the pin to? Empty is every one. A name not of the row's dependency is `TargetNotOfDependencyError`; a steam row naming two is `SeveralDepotTargetsError`, since a depot pin is one target. |
| Resolve | `Resolver` | Which targets does the pin lock? The rows' `targets:` unioned per package, a bare row widening the union to every target the version publishes; a version missing a named target is not a candidate. The block is written under `targets` when `PackageVersion#targets` names the variants as dev targets, each entry the target's hash alone, under `platforms` (brew's bottle tags, hash and bottle URL for audit) when it does not. |
| Install | `DependencyTargetSelection` | Which locked targets does this install fetch? `fetches?(target)`: one with no platform always; a platform-bound one when its platform is the side's executing platform or one a demanding dev.yml target builds for (`Demand#platforms`). Composed once by `Cli::LockInstaller` (`for(executes:, demand:)`), handed through the Registry to the integrations that lock several targets. |
| Fetch | `FicsitRepository#download_url` | Where is a fetched target's zip? Asked of ficsit.app by the pin's `mod_id`, version and the target's SMR name, after the content-cache check, so a URL never rides the lock and a cached `dev up` makes no request. The integration takes the repository through its constructor; a `link` a pre-dev#835 lock still carries is not read. |
| Path | `Accessor` | Which locked target does this operand name? Below. |

The forge's spelling of a variant is its integration's, in one table
read both ways. `FicsitTarget` (an enum over ficsit.app's `Windows`,
`WindowsServer`, `LinuxServer`) answers `dependency_target(mod)` — the
client is the mod on `win64`, a dedicated server a `server` role on its
platform — and `of_dependency_target(target)` back;
`FicsitIntegration.locked_targets(pin)` reads a pin's block through it,
and `cache_key` keeps the forge spelling so a relock finds every blob
where it is. `SteamIntegration::PLATFORM_TYPES` maps a target's platform
to steamcmd's `linux`/`windows`/`macos`; the pin's one target is written
by the `steam` verb with no facts (Steam publishes no hash), the depot
the row names or the dependency on `linux64`. A gh release needs no
table: a dev-released upstream's assets are target names, and a foreign
release's `assets:` glob with `{os}`/`{arch}` is its mapping, kept in
the materialization. Nothing outside these classes spells a forge's
name.

### Naming a locked target: `dev deps path`

`Accessor` answers `dev deps path` over the lock and the artifact store,
for the pins whose integration places something a script can use
(`Accessor::INTEGRATIONS`: ficsit, xcode, gh, steam, egs, wwise). It
lists every target those pins publish, in lock order, as a
`LockedTarget` (pin and target): a pin's `targets:` block keys, read
through `FicsitIntegration.locked_targets` for a ficsit mod, else the
one target named by the dependency.

The operand admits a `LockedTarget` when it is the name or a prefix of
it ending on a segment boundary (`SML` and `SML-server` admit
`SML-server-linux64`; `SML-ser` admits nothing). One admitted target
answers; none is `TargetNotLockedError` listing what is locked; several
is `AmbiguousTargetError` listing them — each qualified by its
integration only when the admitted set spans more than one, so the
qualifier is read off the message. The two-operand form (`dev deps path
ficsit SML-win64`) restricts the candidates to one integration's pins
first; a word that names no answerable integration is `UsageError`. The
rule is the one `Cli::TargetSelector` applies to dev.yml's targets, in
the same words, over a set where a name may legitimately recur (a gh
`SML` and a ficsit `SML`), which is why admission is by prefix across
every pin and never a pick between two.

The artifact is where the integration placed it, asked of the
integration: a ficsit zip is the store blob at
`FicsitIntegration.cache_key` for the target's locked hash
(`NotCachedError` names the install that fetches it — where its
platform executes, or `dev up --target` for a target that builds for
it); an Xcode is `XcodeIntegration.developer_dir`; a gh, steam, egs or
wwise tree is `store.tree(placed_by.tree_key(pin))`, the placing
class's rule (`Accessor::TREE_INTEGRATIONS`), with a tree locked to
another host refused naming the side that holds it. The path is the one
line on stdout, where `$(dev deps path …)` reads it.

## Requirement semantics per integration

Every declaration verb takes the same optional positional: a requirement
in semver range syntax (`"4.0.1"`, `"^1.2"`, `"~18"`, `">=2 <3"`), parsed
once into a `Requirement`. Keyword sugar stays where a channel's own
spelling is the natural one — brew `version: "18"` and `brew "llvm@18"`
both mean `"~18"`, a gh `tag:` or a steam `buildid:` is an `Exact` — and
a verb given both spellings refuses (`TwoRequirementsError`). What a channel
does with the requirement is one of three things.

- **Translate** — the channel's tool solves. `GemScheme#render` turns the
  requirement's comparator terms into a `Gem::Requirement`, and
  `BundlerLocker` writes that into the Gemfile — the one place bundler's
  grammar is written.
- **Evaluate** — dev picks. The scheme reads `Requirement#bounds` (the
  comparator terms, `^` and `~` expanded to their floor and exclusive
  ceiling) against its own ordering of the universe's versions, and the
  Resolver takes the max of what the universe's series heads admit
  ([dependencies.md](dependencies.md#series-heads)); which series a
  version belongs to is the scheme's `series_of`, answered by
  `TagScheme` and nil elsewhere. `RangeScheme` is this once; a subclass
  supplies the ordering alone, and names what a prerelease is
  (`prerelease_base`) so node-semver's rule — a prerelease is a candidate
  only where a term names a prerelease of its release — holds under every
  ordering.
- **Refuse** — the channel has nothing to range over. `supports?` names
  the forms it takes, and the Resolver refuses the rest at declaration,
  before any universe is read, with `supported` as the reason.

| Integration | Scheme | What the requirement means |
| --- | --- | --- |
| bundler | `GemScheme` | Translated: `render` hands bundler the comparators the range means. `satisfies?` then confirms the lock's singleton choice. Everything else on the line (`require:`, `git:`, `path:`) is the declaration's options, written as gem options. |
| ruby | `GemScheme` | Evaluated with rubygems' ordering over the row's tap's `ruby@X.Y.Z` family (`tap:`, as a brew row spells it) (one immutable formula per patch, enumerated from `brew tap-info`): `"4.0.6"` pins, `"~4.0"` ranges, a bare minor `"4.0"` is `"~4.0"`. Resolves, locks (`ruby:`) and installs as a brew pin (`install_alias: :brew`). |
| pip | `Pep440Scheme` | Evaluated with PEP 440 ordering (dev < pre < release < post, epochs) over the releases pip can install — `PipRepository` leaves out a release with no files, or none that is not yanked. `~2.0.3` reads as PEP 440's `~=2.0.3`; a pre-release or dev release is excluded unless a term asks for one (`>=0.27.0rc1` admits `0.27.0rc1`; `>=0.22` locks `0.26.0` past it), as pip excludes them. |
| luarocks | `RockScheme` | Evaluated over `major.minor[.patch]-revision`; a revision is a release above the unrevised version. |
| ficsit | `SemverScheme` | Evaluated with semver.org's precedence (`SemverVersion`). The `version:` keyword is the positional under the name SMR writes it as (`version: "^3.12.0"`); the ranges SMR writes on a mod's edges parse as any requirement does. |
| brew, python | `BrewScheme` | Evaluated over the formula family's real stable versions — the bare spec's and its versioned siblings' (`llvm` 21.1.0, `llvm@19` 19.1.7, `llvm@18` 18.1.8) — with Homebrew's own ordering (`BrewVersion`: `3.11.4_1` above `3.11.4`, `1.0r3` above `1.0`, `1.0.0-beta` below `1.0.0`). `brew "llvm@18"`, `brew "llvm", version: "18"` and `brew "llvm", "~18"` are one declaration, named `llvm`; the member chosen rides its `version_suffix` fact into the pin, and `BrewIntegration` installs `llvm@18` from it. The `python` verb's minor is the same sugar over homebrew/core's `python@<minor>`. A family with one version satisfies `Any` or its exact version; a range over it is refused naming that version (`refusal`), rather than satisfied today and unanswerable when brew moves the formula. |
| cask | `CaskScheme` | Refused: `Any` alone. Homebrew publishes no versions for casks and a versioned cask is its own name (`brew "temurin@21", cask: true`). |
| gh | `TagScheme` | Evaluated over the repo's releases and tags: `tag:` is an `Exact` matched by name as spelled (`"5.6.1-css-83"`, `"toolchain-2"`); the positional ranges over the tags that are versions, a leading `v` read past, with rubygems' tolerant ordering. A gh declaration never floats to the latest release: it names a requirement, a `tag:` or a `sha:`. `sha:` is a revision (continuous space, `at`), a full 40-hex commit SHA; a commit publishes no release, so a `sha:` pin is a source tree. |
| cmake | `GitScheme` | `TagScheme` over the version's `ref` fact (the enumerated `ls-remote` refs): `tag:`/`branch:` are an `Exact` ref by name, the positional a range over version tags. `commit:` is a revision (continuous space, `at`). |
| steam | `SteamScheme` | Refused beyond `Any` and `Exact`: the universe is one branch's current buildid (`app:` and `branch:` are the declaration's `SteamBranch` coordinate), so there is no range to pick over until a build history exists. `buildid:` is an exact assertion that fails loudly when it is no longer the branch tip — the failure names the current tip and the two ways out (bump `buildid:`, or drop it to follow the branch). A branch the app does not publish is the repository's `BranchNotFoundError`, naming the branches it does. |
| url, egs, xcode, wwise, image | — (no scheme) | Refused beyond `Any`, with no options: the address is the whole ask. url's universe is an observable-now singleton (egs, Epic's BuildPatchTool zip, is a url universe under its own symbol so pinning it contributes the `deploy egs` channel); xcode and wwise are revision-addressed (Apple publishes no registry; Audiokinetic's sits behind a login resolution never holds). A url `tag:` is a display label riding materialization; a wwise `integration:` is the companion package's version, an install instruction riding materialization alongside `ue:`. |

The language is dev's; the meaning of a version string is each
channel's. `Requirement` keeps a comparator's version as written (brew's
`3.11.4_1` is no semver version, and parses), and only `^` and `~`
demand a version semver can bump. Repositories translate upstream syntax
into the language at the `find` seam, so a requirement crosses the
system boundary exactly once. Dev-native territory with no upstream
scheme to inherit orders by semver (`SemverScheme`).

Scheme failures split by whose fault they are:
`VersionScheme::InvalidRequirementError` (the requirement names a version
this channel cannot read — the declaration is wrong, and it propagates)
vs `VersionScheme::InvalidVersionError` (the universe contains a version
that ignores the ecosystem's conventions — the Resolver skips that
candidate). `Resolver::UnsupportedRequirementError` is the channel
declining a form (`supports?`) or a universe declining one it supports in
general (`refusal`); both name the declaration and what the channel takes.

Design notes: [ADR-0015](DECISIONS.md#adr-0015--one-requirement-language-for-every-declaration).

## Integrity regimes

Who guarantees the bytes you install are the bytes that were resolved:

- **dev-enforced** — the repository reports a digest fact, the pin carries
  it, and the integration verifies downloaded bytes against it before
  handing them to the artifact store. ficsit (per-target SHA256 from the API), url and egs (trust-on-first-use:
  download at resolve time, hash, pin; the digest also keys the egs tree), pip (sdist SHA256 from PyPI's
  JSON API), bundler (`Gemfile.lock` CHECKSUMS, verified by
  `bundle install --frozen`).
- **tool-enforced** — the ecosystem tool verifies integrity itself at
  install; dev records what it can for audit but doesn't gate on it.
  brew (every bottle's SHA256 and URL ride the pin's `platforms` block
  for audit; the check at install is brew's own), gh (release assets carry
  API digests; `gh` downloads), steam (Steam's own depot verification),
  luarocks (rockspec digests checked by luarocks).
- **identity-as-integrity** — git SHAs (cmake `commit:`, gh `sha:`):
  pinning the 40-char commit *is* the integrity statement; there is no
  separate digest. A gh commit is dereferenced through GitHub's tarball
  endpoint over gh's authenticated channel, where a commit the repo does
  not have answers 404 — the address's existence check, at install.

A nil `PackageVersion#digest` means exactly "upstream publishes none" —
never "we didn't bother".

## Transitive-dependency regimes

Who owns an installed package's transitive closure. The claim travels
*with the data*: each repository constructs the `Declarations` variant its
regime warrants, so construction is the dispatch — there is no registry
attribute, repository enum, or resolver guard to drift out of sync.

| Regime | Integrations | Claim | How transitives happen |
| --- | --- | --- | --- |
| dev-resolved | ficsit | `Resolved(declarations)` | The resolver walks the declarations, inheriting the parent's `Scope`; every transitive becomes its own pin. The declarations are the `Plugins` references the version's `.uplugin` was uploaded with; for a mod dev deploys, the `ficsit` publisher writes them from the lock's exported pins (`FicsitPeer`), so the edge a consumer walks is the upstream's lock. |
| dev-resolved, published | gh, for a release dev cut | `Published(reader)` | The release's `release.json` records the pins its archives export (`Deps::PublishedPin`: address, exact version, locked targets, and the carried pin — source, digest, the integration's facts). The listing that enumerates the universe does not carry them, and only the version picked is walked, so the claim is read on the pick — one asset download — and each export becomes an `Edge` under the row's `Scope`: a declaration at its address and exact version, minted from the carried pin without asking its universe (a brew formula the tap has moved past still locks at the upstream's version), or resolved against the universe when the export was written as a coordinate alone. A package the project declares itself is the project's: its own row resolves, the carried version is not used. |
| tool-locked | bundler | `ToolOwned` | `BundlerLocker` makes the tool solve the whole set up front (`bundle lock`); the repository reads pinned versions back. |
| tool-at-install | pip, luarocks, brew | `ToolOwned` | The tool resolves the closure when it installs; dev pins top-level packages only. |
| self-contained | steam, git, xcode, wwise, url, egs — and gh, for a release without `release.json` | `Resolved([])` | Nothing to resolve: the artifact carries everything it needs. steam/git/xcode/wwise/url/egs guarantee it by construction; gh's is a usage contract (prebuilt assets are baked; a source build's needs are declared by the consuming project) until subproject resolution lands. |

Two standing decisions:

- **Lock files are never availability facts.** A repository answers "what
  exists now"; an integration's lock file is a past solve's snapshot, so
  its graph is never mined for `Resolved` declarations.
  `BundlerRepository#find` reading `Gemfile.lock` is consistent with this:
  the Locker regenerates that file in step 1 of the same run, and even
  then only pinned versions are read — bundler stays `ToolOwned`.
- **`Resolved([])` and `ToolOwned` are different claims.** "This version
  affirmatively requires nothing" and "the tool owns a closure dev can't
  see" used to collapse into the same empty array; the sum type keeps a
  future solver from walking a universe that was never observable.
- **A `ToolOwned` tool keeps its fetch, its integrity check and its
  install; dev owns only where the tool caches.** Bundler, brew and pip
  each download into a tool cache the artifact store hands them
  (`ArtifactStore#tool_cache` — `BUNDLE_USER_CACHE`, `HOMEBREW_CACHE`,
  `PIP_CACHE_DIR`), under the data root, so the host, the container that
  mounts the root and a cold run see one cache and `dev cache gc` can
  reclaim it. dev never reads or writes inside a tool cache and reclaims
  one only whole (`--tool-caches`): the contents are the tool's, verified
  by the tool's own lock (`Gemfile.lock` CHECKSUMS, bottle digests, wheel
  hashes), and pulling those bytes into dev's blob store would make dev a
  second owner of their integrity. A tool handed a cache here must be
  safe under concurrent writers — two checkouts installing at once — which
  is dev's requirement of it and one every such tool already meets for
  its own users. luarocks has no download cache to point, so it gets none.

### Exports across the release boundary

A `gh` row naming a release dev cut inherits the pins the release's
archives export, the way a target inherits a sibling's `exports:` along
a `depends_on:` edge inside one project. The edge has a write side in
the lifecycle and a read side here, meeting at `release.json`.

The write side is `release <version> <target>` on the host that
packaged: `Lifecycle::Closure#exports(target)` names the groups the
build exports across the boundary — the declaration's `exports:` and
those of the targets it `depends_on:`, never its `deps:` — and
`Lifecycle::ExportedPins` reads the lock's pins in those groups into one
`Deps::PublishedPin` each: the pin's address as its repository
reads it back (`Repository#address_of`, the coordinate written
self-describing by kind), the exact version locked, the targets its
`targets:` block keys, and the pin itself — its `source`, its `hash`
and its metadata, the integration's facts; its placement and
admissions stay behind, since the consumer's own walk restates them. What exports is the integration's kind (`Registry.kinds`):
packages do; the interpreters, the gems and pip pins under them, and
images never. The exports ride
the build's fact into the archive's `release.json` entry
([lifecycle-architecture.md](lifecycle-architecture.md)).

The read side is the `Published` claim. `GhRepository#find` enumerates
the repo's releases without their assets' content; a version whose
release carries a `release.json` asset gets
`Declarations::Published.new { … }` as its claim, a reader over the one
asset, and a release without one gets `Resolved([])` as before. The
Resolver reads the claim on the pick alone (`Resolver#universe_edges`):
one `gh api` download of the asset, `Manifest::Release.exported_pins`
over the document — the union across its archives, each address once,
read without the upstream's target grammar since the consumer has no
`dev.yml` of the upstream — and one `Declaration` per export at its
address with an `Exact` requirement on its version, queued under the
`gh` row's `Scope`. From there an exported pin is an ordinary
declaration: it resolves from its own channel, is held to the single-ask
rule against the consumer's own rows, and locks every target its version
publishes — the export's `targets` are a fact recorded, not a narrowing,
and the install selects by platform as for any pin.

## Integration tooling

An integration may need tooling of its own — `XcodeIntegration` shells
to the `xcodes` CLI, `WwiseIntegration` to `wwise-cli`. In the model
such an integration is a library dev happens to carry: a separate
dependency with tooling of its own, which a project reaches by
declaring the integration. dev models it as exactly that, inside dev,
without publishing anything.

**Where the tooling is declared.** In dev's own `dependencies.rb`, in a
group of the integration's name — `host :darwin do group :xcode do brew
"xcodes" end end`, `group :wwise do brew "wwise-cli", tap:
"d3mlabs/d3mlabs" end` — and owned by a target of dev's `dev.yml`:
`xcode-integration: { packager: none, deps: [xcode], exports: [xcode] }`.
The target ships nothing; it is the ownership (the group is this
target's, not dev's root tooling), the `dev up --target
xcode-integration` handle, and the thing that moves to its own repo if
the integration is ever extracted. The integration class names the group
(`Integration.tooling_group`, nil for an integration needing nothing),
and the registry consistency test holds the three together: a tooling
group is pinned in dev's lock and owned by its target.

**Where the version is decided.** In dev's `deps.lock`, by dev's own
`dev deps update`, once. The pins reach an installed dev as **carried
exports**: `dev-core` declares `carries: [xcode-integration,
wwise-integration]`, so `release <version> dev-core` records in its
`release.json` entry, under `carries` and by group, the pins of the
groups those targets export (`Lifecycle::ExportedPins#carries`,
`Manifest::Release::CarriedExports`) — each pin whole, placement
included, since the needs table is built from it. The brew publisher
writes them into the installed tree as `carried-exports.json` when it
renders the formula's install region, and `IntegrationNeeds#table`
reads that sidecar into the needs table: integration symbol → the pins
of its tooling group. In dev's checkout there is no sidecar and the
table is read from the checkout's own lock. This is the export rule of
a library's recipe target (the group a target `exports:` crosses to the
consumer at the version the library locked) with the dev install as the
carrier instead of a release; a consumer of a `dev-core` release
through a `gh` row sees the archive's `exports` and nothing of its
`carries`. A dev with neither sidecar nor lock beside it needs nothing,
and the integration's own refusal names the missing tool at install.
The one validation with teeth is `SelfNeedError`: a tooling group may
not pin the integration's own type, because the installer orders
integration batches by the needs graph and a self-edge is a cycle it
could only refuse.

**The walk.** When the Resolver mints a pin for a declaration whose
integration has needs, it queues each tooling pin as a
`ScopedDeclaration` (the package at its address, at exactly the pin's
version) under the *using declaration's* `Scope`: the need takes the
user's group and environment, narrowed by where dev's lock holds the pin
— one declaration per environment it is held in, one universal when it
is held everywhere (`xcodes` is held on the darwin host in dev's lock;
used from `group :editor` it locks as `brew`/`xcodes` in `:editor`, held
in the darwin host; used from inside an image's block it applies nowhere
and is dropped). When the need's turn comes it is minted from the carried
pin — `PackageVersion` built from the pin's version, source, integrity
and metadata; its placement is the project's walk's to restate — so no
universe is asked and a project's `dev deps update` moves a need only
when the installed dev's carried pins moved. The need is recorded as
admitted by its integration (`Admission::ByNeed`); after the walk every
needed pin holds its admissions (sorted, deduplicated), which the lock
writes as `needed_by: [xcode]` after the pin's metadata. A project that
also declares `brew "xcodes"` takes the version over: its row resolves
against the universe as any other, one pin in the project's scope,
admission kept — the project locks what it declares, dev what it does not.

**Why the installer orders by this graph.** A need's admission is exactly the
edge "install me before the integration that needs me". The Installer
batches pins per integration instance and sorts the batches
topologically: the host prerequisite (brew, `host_prerequisite?`) first,
then each needed pin's batch before its users'. Groups no longer order
anything — `:build` used to install first as a proxy for this graph;
`xcodes` and `wwise-cli` in a project's build group were the symptom.
The graph is read from the lock, so install needs no manifest and no
resolution.

## Adding a new ecosystem

1. **Repository** — subclass `Repository`, implement `find(id) ->
   Package`. Report facts for every published version — enumerate the
   whole discrete universe; identity is the only input. If the ecosystem
   also has a continuous space (addressable revisions between published
   versions, like git SHAs), override `at(id, revision)` as a *pure* lift
   — no I/O; the address is verified at install. Facts are unconditional
   — never read install instructions, which don't reach this seam. State
   your transitive regime by construction: build the `Declarations`
   variant your ecosystem warrants, translating upstream requirement
   syntax into dev's `Requirement` as you do (no upstream scheme means
   SemVer). Where the publisher's variants are dev targets, report each
   artifact's `DependencyTarget` in `PackageVersion#targets`, mapping
   the forge's spelling in a table your integration owns
   ([Dependency targets](#dependency-targets)); a publisher whose
   variants are not (brew's bottle tags) reports `platforms` alone.
   Raise a subclass of `Repository::PackageNotFoundError` when the
   identity doesn't exist. Never pick a version.
2. **Scheme** — if your ecosystem has a total order over its versions,
   subclass `RangeScheme` and supply `comparison_key` (a coordinate read
   into something `<=>`-comparable, raising your nested
   `InvalidVersionError` for what it cannot read); `satisfies?` and
   `sort` follow from it. Otherwise subclass `VersionScheme`: state the
   forms you take with `supports?`/`supported` and implement
   `satisfies?`/`sort` for them. Override `refusal` when a form you take
   in general cannot be answered over a particular universe (a
   one-version brew family), and `unsatisfied` only when your ecosystem
   can say *why* nothing matched better than the Resolver's generic
   message (Steam's moved branch tip). If your tool solves, add `render`
   for the Locker to hand it the requirement in its own type. Every
   ecosystem states its real semantics — there is no satisfies-everything
   scheme; an ecosystem whose address is the whole ask registers
   `scheme: nil`, and only `Any` with no options is legal against it.
3. **Locker** — only if the ecosystem's own tool must own the whole-set
   solve (transitive co-resolution you can't reproduce): subclass
   `Locker`, make the tool materialize its lock, and have the repository
   `find` read it.
4. **Integration** — subclass `Integration` to install pins: fetch,
   verify against the pin's hash, place. Never transform what you
   fetched beyond unpacking it; a step over the placed tree is a dev.yml
   `builder:` target's. If your pins lock several targets, take a
   `DependencyTargetSelection` through the constructor (name
   `target_selection` in the registry entry's `integration_needs`),
   fetch the targets it `fetches?` and note the rest through the Ui. If
   it shells to tooling of its own, declare that tooling in dev's
   `dependencies.rb` under a group of the integration's name, own and
   export the group with a `<symbol>-integration` target in dev's
   `dev.yml` (`packager: none`, `deps: [<group>]`, `exports: [<group>]`),
   add the target to `dev-core`'s `carries:`, name the group from the
   class (`tooling_group`), and `dev deps update` — consumers receive
   the pin as dev locked it, admitted by the integration, installed
   before your batch. Needs must be pins of *other* integrations
   (`SelfNeedError`). The three ownerships are one rule: the tooling is
   a group of the manifest that owns the integration, named by the
   class, locked there, and carried to consumers by the publisher of
   the channel the integration arrives through — for a built-in, dev's
   own manifest and the brew formula's sidecar.
5. **Registry** — add the `Entry`. The consistency tests will hold you to
   it — including that a tooling group is pinned, owned, exported and
   carried.
6. **DSL** — add the declaration verb in `dsl.rb`, and its symbol to the
   consistency test's `DECLARATION_INTEGRATIONS`.

## Decision gate: who owns the solve

Two models for whole-set dependency resolution:

- **A. dev-owned** — dev enumerates universes (`find`), evaluates
  requirements (schemes), and picks versions, including joint requirement
  satisfaction across the graph. Full control; enables cross-project
  resolution of another repo's `dependencies.rb`; requires implementing
  real dependency solving per ecosystem.
- **B. tool-owned** — the ecosystem tool solves (bundle lock / pip /
  luarocks at install), and dev records its answer.

**Current stance: per-ecosystem hybrid, leaning A.** The interfaces are
Model A's — `find` + schemes + Resolver choice — and ficsit already
resolves fully dev-owned (universe, ranges, transitives). bundler stays
tool-owned behind `BundlerLocker` because reproducing Bundler's joint
solve is high cost for zero behavioral gain. pip and luarocks currently
pin top-level packages dev-owned and let the tool resolve transitives at
install, same fidelity as before.

Revisit (the gate): if we need cross-ecosystem joint solving, offline
resolution of a foreign project, or reproducible pip/luarocks transitive
pins, the missing piece is per-ecosystem *declared-deps facts* (a
`Resolved` claim in `find`) plus a backtracking solver in the Resolver —
the interfaces already accommodate both (`PackageVersion#declarations` is
the slot). No interface change is expected; the cost is per-ecosystem
declaration enumeration and solver work, so pay it per ecosystem when the
need is real, not up front.
