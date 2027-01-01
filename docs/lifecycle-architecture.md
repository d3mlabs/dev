# Lifecycle architecture

How `lib/dev/lifecycle` turns a `dev.yml` into the verbs `build`,
`package`, `deploy` and `release`: the classes, the ports between dev
and a toolchain, how a verb's output reaches the terminal, and what to
build when adding a builder, packager or publisher. The operator's view
is [lifecycle.md](lifecycle.md); the design record is
[ADR-0013](DECISIONS.md#adr-0013--the-lifecycle-model-targets-derived-builds-two-ports-a-stamped-store).

## Ontology

One class per noun, none playing two roles.

| Concept | Class | What it is |
| --- | --- | --- |
| Target declaration | `Lifecycle::TargetDeclaration` | One entry of `dev.yml` `targets:`: the axes it varies over (`platforms`, `configs`), a builder spec, a launcher spec, a packager spec, an environment and its edges — the lock groups it consumes (`deps`, defaulted by shape: `[build, project]` with a builder) and exports (`exports`, `[project]`), and the target names it `depends_on` — shared by the targets it declares. |
| Target | `Lifecycle::Target` | One point of declaration × platform × config, fully qualified, with one name: what `build`, `run` and `package` act on. |
| Target pattern | `Lifecycle::TargetPattern` | A target name with an axis left out; names the set of targets it leaves open. What a verb's positional, a `targets:` entry and a check's `target:` parse to. |
| Closure | `Lifecycle::Closure` | The project's dependency graph resolved at load against the lock's groups and the declared targets: for a target, the groups that install before it (its declaration's `deps`, then along every `depends_on` edge the dependency's `deps` and `exports`, transitively), each group with the platforms it is consumed at (the target's own for its `deps`, the exporter's along an edge), and the targets built before it, in dependency order — and the groups a consumer of its artifact inherits across the release boundary (its `exports` and those of the targets it builds on, never its `deps`). A bare `depends_on` name is read as the consuming platform's target; a qualified one as itself. Refuses a group the lock pins nothing in (listing the lock's groups), an edge that spells no target or admits several with no same-platform target to read it as, and a cycle. Built by the composition root beside the placements; `TargetDemand` reads it for the verbs and for `--target`, `ExportedPins` for `release`, `Cli::CrossEdgeCheck` to refuse at load a cross-platform edge the consumer's environment cannot execute. |
| Artifact | `Lifecycle::Artifact` | What `package` makes of one build: the archive beside its `build-id.json`, in the store. A directory without the manifest is not one. |
| Manifest | `Lifecycle::Manifest` | `build-id.json`: the stamp, the build, the sha and dirtiness, the build id, the archive's name and digest. |
| Build id | `Lifecycle::BuildId` | `<semver>+<sha>`, with `.dirty.<instant>` or `unknown.<instant>` when the tree or git cannot vouch for it. |
| Store | `Lifecycle::Store` | `<data root>/artifacts/<project>/<target>/`, one directory per declared build, keyed by the project's `name:`. Reserves `.<channel>/` as a publisher's scratch and `.releases/<tag>/` for a release's assets as the forge has them (linked there by `release`, downloaded there by `deploy --release`). Enumerates and removes its own directories (`orphans`, `release_dirs`, `remove`) so no policy walks the layout. |
| Store gc | `Lifecycle::StoreGc` | The lifecycle half of `dev cache gc`: reclaims a build directory stamped from another commit or a dirty tree, and one no declared build accounts for; keeps the current artifact whole, stage included, and a stage no manifest vouches for; reclaims `.releases/<tag>/` written longer ago than the `--ttl`. Outside a checkout nothing is stale. |
| Store status | `Lifecycle::StoreStatus` | The lifecycle half of `dev cache status`: each artifact with StoreGc's verdict — current at the checkout's commit, stale and why, or an orphan — and each release download by its age against the `--ttl`. A report; removes nothing. |
| Channel | `Lifecycle::Channel` | Where shipments go: a name, the target patterns it accepts (the shape of one shipment; the config named where the declaration has several) and a publisher spec. Declared under `commands: deploy:`, or contributed by the lock under an integration's name over every packageable declaration whose config is not a choice. |
| Shipment | `Lifecycle::Shipment` | One archive as `deploy` hands it to a publisher: file, build, build id, digest, its **provenance** (`Lifecycle::Provenance`, sealed): `Store` (the tree it was packaged from) or `Release` (the tag and the commit `release.json` records), and its **exports** — the pins its build exports across the release boundary (`Deps::PublishedPin`), read from `release.json`'s entry for a release's archive and from this host's lock (`ExportedPins`) for a store artifact. The provenance decides the track and what a script is told; how a publisher ships the bytes does not depend on it, and what it declares the archive requires reads the exports the same way from either source. |
| Track | `Lifecycle::Track` | `testing` or `live`. Decided by the provenance, never the operator. |
| Publisher | `Lifecycle::Publisher` | The channel's protocol: ships the selected shipments on a track with a scratch and answers with a receipt, declares how its destination keeps its head, may preview its destination for `--dry-run` (what it holds, what would move; nothing by default), and may refuse the tree `package` is about to archive for it (accepts any by default). `ScriptPublisher` is the `run:` form; an integration publisher is set on its registry entry. |
| Acceptance | `Lifecycle::Acceptance` | The destinations' say over a tree before it is archived: the publisher of every channel whose accept set holds the build, shown the tree the packager selected, in channel order; the first refusal is the packager's failure. The empty set is the identity (`dev pack`, a project with no channels). `PackageCommand` builds it per build; the packager only presents the tree. |
| Head | `Lifecycle::Head` | What a channel answers when asked for a series and nothing finer. `release` never moves a head; `deploy` moves exactly one. Read by a lock's range (`^1`, `>=1.2 <2` alike: a range resolves among the releases at or before the head) and by a workflow's `uses: …@v1`, from one pointer; an exact `tag:` names a release and reads no head. Reads no `Requirement` or `VersionScheme` itself — gating a range by the heads is the resolver's. Holds dev's half of the mechanism, `Head.derive`: the greatest non-prerelease version among a store's, within a series. |
| Head strategy | `Lifecycle::HeadStrategy` | How a destination keeps its head, declared by every publisher: `pointed` (a movable pointer — a tag, a formula's stable spec, a branch's live build, a label — that `deploy` moves and a rollback moves back) or `derived` (versions and no pointer — rubygems.org, bare tags — so dev computes the head by `Head.derive`). A closed set: a destination fitting neither is a third strategy to name here, never a publisher's special case. |
| Series | `Lifecycle::Series` | Every version of one major, named `v<major>`. What `^1` and `@v1` name, and what a head is kept per: one pointer per series on a pointed channel, that major's greatest release on a derived one. A deploy never crosses a major. |
| Receipt | `Lifecycle::Receipt` | The publisher's one-line statement of what it did, and an optional hint. What the deployment's status carries. |
| Deployment record | `Lifecycle::DeploymentRecord` | What dev says about one deploy: channel, ref, track, builds with ids, outcome, receipt. One per distinct commit among the shipped artifacts. |
| Deployment ledger | `Lifecycle::GithubDeployments` | The records as GitHub Deployments, written and read through `gh api`. `Lifecycle::Deployment` is one as the forge holds it (id, time, page); `Lifecycle::DeploymentState` is its status. |
| Release tag | `Lifecycle::ReleaseTag` | `v<version>`: what `release` cuts, what a release's deployments are recorded against, what `deploy status --release` reads. |
| Release targets | `Lifecycle::ReleaseTargets` | What a release contains: the packageable targets `release.targets` names (the config named where the declaration has several), or every target of every packageable declaration under `release: {}`. Owns the list's rules; every declared channel's targets are within it. |
| Release cut | `Lifecycle::ReleaseCut` | The git half of `release`: a clean tree on a branch, the `VERSION` bump with the `Gemfile.lock` lines mirroring it (`Lifecycle::ProjectVersion.files`), the tag, the push. Read into a `Plan` first; resumable when HEAD is already tagged. |
| Exported pins | `Lifecycle::ExportedPins` | What a build's archive exports to a consumer of the release, as its `release.json` entry records it: the lock's pins in the groups the target exports across the release boundary (`Closure#exports` — its `exports:` and those of the targets it builds on), each at the address its repository reads back from the pin, at the version locked, with the targets its pin locks. What exports is the integration's kind (`Deps::Registry.kinds`): packages, never the interpreters, the gems and pip pins under them, nor images. Reads the lock when asked — after the build — and refuses naming `dev deps update` while the graph is unbound. |
| Release assets | `Lifecycle::ReleaseAssets` | An artifact's archive under its release name, `<target>-<version>.<ext>` (a split set's parts and a rewritten `MANIFEST`), with the entry `release.json` records for it. Each asset is a hard link to the store's file, gathered in the store's `.releases/<tag>/`, so the release costs no bytes and outlives the slot's next packaging. |
| Part list | `Lifecycle::PartList` | A split archive's `MANIFEST`: `<sha256>  <part>` per line, the shape `sha256sum -c` reads. Written by the archive, renamed by the release assets, read back by the release download. |
| Release archive | `Lifecycle::GithubReleases` | The release on the forge: created once as a draft, assets uploaded with `--clobber`, listed and downloaded back by name, published (as latest, or not when a head owns that designation), its facts (`immutable`, `prerelease`) read back. Through `gh`. |
| Release facts | `Lifecycle::ReleaseFacts` | What a release's hosts tell its cut, through the forge: one fact per build (`<target>-<version>.release.json`, `Manifest::ReleaseFact`), recorded by the unit after that build's assets are on and read back by a unit run again; `release.json` composed from all of them by the cut before the publish. Never merged on the hosts — one file per build, never the bytes. |
| Release upload | `Lifecycle::ReleaseUpload` | The forge half of `release <version> <target>` on the host that packaged: refuses before the build a tree that is dirty, not at the version, or whose tag has no release; after it, reads the build's fact — a fact at this build id with its asset on is the work done — else gathers the artifact under its release names (`ReleaseAssets`) with the pins it exports (`ExportedPins`), uploads them, records the fact. |
| Heads on the forge | `Lifecycle::GithubHeads` | The gh channel's heads as the repo keeps them: one series tag `v<major>` per deployed series (read from the `v`-tag refs, created or force-moved through the git refs API) and GitHub's latest designation (`gh release edit --latest`). `Deps::GhPublisher` reads them into a candidate and moves them. |
| Release archives | `Lifecycle::ReleaseArchives` | A cut release read back for `deploy --release`: `release.json` downloaded fresh, the selected archives downloaded into `.releases/<tag>/` and verified against its digests; a verified file is not fetched again, a failing one is removed and refused. |
| Snapshot | `Lifecycle::Snapshot` | The working tree as a runner reaches it: a commit through a temporary index (`Lifecycle::SnapshotCommit`) on a `Lifecycle::SnapshotBranch` (`dev/build/<runner>/<id>`) at `origin`, for as long as the dispatch needs it. `Lifecycle::SnapshotSync` runs the step; `Lifecycle::SnapshotBranches` prunes the leftovers; `Lifecycle::WorkflowTriggers` reads the project's workflows for the `on: push` refusal. |
| Workspace | `Lifecycle::Workspace` | What a build host holds of the project tree while a verb runs there, as the transport delivered it; sealed, two shapes: `Workspace::Snapshot`, the pushed snapshot a runner fetches (`snapshot <sha>` on the crossing line), and `Workspace::Mounted`, the checkout bind-mounted into the container at its own path (`the checkout, mounted`). Each side that runs in a workspace cases over the shapes and refuses the one that is not its delivery. |
| Verb invocation | `Lifecycle::VerbInvocation` | A verb as a remote host runs it: the words after `dev` with the build fully qualified and the dispatch flags consumed, plus what to bring back (`Lifecycle::ArtifactFetch`: the workflow artifact's name and the store directory it lands in). |
| Workflow run | `Lifecycle::WorkflowRun` | One run of a dev workflow as the forge lists it: id, page, status, conclusion. `Lifecycle::WorkflowRuns` is its client over `gh` (dispatch — in this repo or another's — locate by snapshot branch or by run name, whether a repo carries the workflow, watch, view, download); `Plan::ActionsExecutor` dispatches the plan workflow through it. `Lifecycle::LifecycleWorkflow` is the contract of the lifecycle workflow file: name, inputs, dev's shipped copy. |
| Carried workflow | `Lifecycle::CarriedWorkflow`, `Lifecycle::WorkflowMarker` | A workflow file a package ships as an adopter's tree carries it (plans#131): the package's template rendered under a marker first line — `# carried from <package> <version> — do not hand-edit; run `<command>` to refresh` — naming the package, the version it was rendered from and the command that refreshes it. Reads the copy back as one of three states: missing, marked (the package and version parsed out, and whether the copy is the render) or unmarked (the repo's own, never written, refused or reported); `converge` is the `init` verbs' write. The old `# mirrored from dev …` line reads as marked and stale one release. |
| Shipped workflow | `Lifecycle::ShippedWorkflow` | A workflow dev ships under `share/workflows/` as a project carries it at `.github/workflows/<name>`: dev's template, the project's copy as a `CarriedWorkflow` with dev as the package at the running dev's version, the `cp` a missing refusal names, and the refusal a dispatching verb gives — missing, or marked and not this dev's render, naming the version the marker carries against the running dev's; an unmarked copy is the repo's and dispatched as it is. `LifecycleWorkflow`, `Deps::RubygemsPublisher` (`dev-publish-rubygems.yml`), `Plan::DispatchWorkflow` (`dev-plan.yml`, the one `dev plan init` renders into the project; its body is `dev-plan-body.yml`, since dev's own checkout carries the stub at the stub's path) and `Fleet::DeployWorkflow` (`dev-fleet.yml`, rendered by `dev fleet init`) each hold one. |
| Step outputs | `Lifecycle::StepOutputs` | What `package` tells the Actions job it runs in (`GITHUB_OUTPUT`): the artifact's name and files, so the workflow uploads what `--fetch` downloads. Inert outside a job. |
| Shell, Git, Gh | `Lifecycle::Shell`, `Lifecycle::Git`, `Lifecycle::GitState` and `Lifecycle::Gh` | The process boundaries: spawning scripts with inherited stdio (`Shell#run`, `#pipeline`), reading the checkout, and `gh` in its captured (`Gh#capture`) and streamed (`Gh#stream`) forms. |

## Ports

Four ports separate dev from the toolchain, the executable and the
destination. The **builder** makes the stage. The **launcher** executes
it (`dev run`). The **packager** turns the stage into the archive. The
**publisher** ships the archives `deploy` selected. The builder never
knows the archive format; the launcher never builds; the packager never
knows the toolchain; the publisher never selects and never rewrites an
archive. Two more separate dev from a runtime's layout, and are an
integration's to contribute: the **runtime** says where a pin
materialised a game root and what it executes; the **peer layout** says
where a pin of its integration lives in one and which of its targets a
destination takes. dev owns the protocol over them (`PeerPlacement`) and
never a path under the root.

| Port | Interface | Implementations | Declared as |
| --- | --- | --- | --- |
| Builder | `Lifecycle::Builder#build(build, stage)` (final: empties and recreates the stage — `StageNotEmptiedError`, naming the blocking directory's owner and mode, when it cannot — then `#fill(build, stage)`, then opens what this user wrote to the store's group, dirs `g+rwxs` and files `g+rw`), `#name`, `#version` | `ScriptBuilder` (`name` = `script`, no version); `CheckoutBuilder` (`name` = `checkout`, no version: the checkout's tracked files, the identity); `Fleet::Builder` (`name` = `fleet`, `version` = the plan schema: the pools file joined with the lock's roles through `Fleet::Planner` over the `Fleet::RoleSource` and `Fleet::RepositoryVisibility` ports, written as `plan.yml`) | `builder: <command>`; no `builder:`; `builder: fleet \| { fleet: { pools: <path> } }` |
| Launcher | `Lifecycle::Launcher#launch(build, stage, args)` — runs the command at the project root under the project's activation (`shadowenv exec --dir` over `ProjectShadowenv#search_root`, the same seam `CommandRunner` uses) with `ScriptEnv.for_run`'s env and the operator's words appended; a nonzero exit is `LaunchFailedError`, carrying the status the CLI boundary exits with | `ScriptLauncher`; no identity — `Target#runnable?` is false without `run:` and `RunCommand` refuses by name before `Ports#launcher_for` is asked (`NoLauncherDeclaredError` is a wiring bug) | `run: <command>` |
| Packager | `Lifecycle::Packager#package(build, stage, archive_stem, acceptance:) → PackedArchive` (`acceptance` unconditional by default; `Archive` shows it the selected tree before writing, the others have no tree to show) | `Archive` (zip or tar.zst, optionally split; over the whole stage or the files its `Lifecycle::FileSelection` — `files:`, gitignore-syntax `Lifecycle::FilePattern`s — selects), `AsIsPackager`, `ScriptPackager`, `NonePackager`; `VendoredPackager` wraps an `Archive` for `vendor: true` | `packager: <name> \| { <name>: { options } } \| <command>` |
| Runtime | `Lifecycle::Runtime#root_of(pin) → Pathname`, `#platform_of(pin) → Platform` | `Deps::SteamRuntime` (the depot's `<tree>/install`; `NotInstalledError` when the tree is not in this host's store; the platform is `SteamIntegration.platform_of`, the pin's one target's) | a registry entry's `runtime:` |
| Peer layout | `Lifecycle::PeerLayout#peer_of(export, destination) → Peer` (the export's target for a `PeerDestination` — a `Runtime`'s platform, or what a `Stage`'s own archive was built for — its path under the root and the lock's hash of it), `#materialize(peer, into:)` | `Deps::FicsitPeerLayout` (`FactoryGame/Mods/<ModReference>`, the content-cached zip extracted; refuses an export the lock does not pin or pins at another version, a pin locking no or two targets for the platform, an Alpakit archive cooked for a target the pin does not lock, a zip not cached) | a registry entry's `peer_layout:` |
| Publisher | `Lifecycle::Publisher#publish(shipments, channel:, track:, scratch:) → Receipt`, `#head_strategy → HeadStrategy`, `#preview(shipments, channel:, track:) → Array<String>` (default: none), `#owns_release_designation? → Boolean` (default: false; `release` cuts with `--latest=false` when any contributed publisher answers true), `#accept!(tree, channel:)` (default: accepts; `Deps::GhPublisher` raises `IncompleteTreeError` over `Deps::SelfContainedTree#gaps`) | `ScriptPublisher`; the lock's integration publishers; `Deps::GhPublisher`, reached by declaration | a channel's `run: <command>`; a registry entry's `publisher:` |

`Lifecycle::Ports` maps a target's specs and a channel's to port
instances. It is the one place that matches the sealed `BuilderSpec`,
`LauncherSpec`, `PackagerSpec` and `PublisherSpec` variants to classes, and it holds the
publishers the lock contributed, by channel name, so a
`PublisherSpec::Integration` resolves to its instance. The manifest's
`builder` and `builder_version` fields are the builder port's `name` and
`version`, so an integration builder's engine tag lands in
`build-id.json` without the verb changing.

A script form reads its parameters from the environment, never from
flags; `Lifecycle::ScriptEnv` builds that environment. The variables and
when each is set are in
[dev.yml](dev-yml.md#the-build-scripts-environment) and
[the channel script's environment](dev-yml.md#the-channel-scripts-environment).

`Lifecycle::Unpacker` extracts an archive into a scratch in every form
`package` writes (zip, `.tar.zst`, a split set through its `MANIFEST`),
for publishers whose destination takes a directory.

`Lifecycle::PeerPlacement` places a build's exported pins
(`Deps::PublishedPin`s, the shipment's) into a bare
`PeerDestination` through the layouts by integration: a `Peer` whose
directory's `.dev-peer` marker records its hash is left as it is, any
other is removed and materialised anew; an export of an integration
with no layout is not placed. `Lifecycle::RuntimePeers` is `run`'s use
of it: the one pin of the target's closure (`Closure#groups`) whose
integration has a runtime and whose platform is this host's is the
destination (`SeveralRuntimesError` for two, nothing for none), the
target's `ExportedPins` the peers. `ScriptPublisher` is `deploy`'s: a
`PeerDestination::Stage` beside each shipment's archive under
`<scratch>/peers/<build>`, emptied first, named to the script as
`DEV_PEERS` when a peer was placed. The registry composes both
(`Registry.runtimes`, `Registry.peer_layouts`); the composition root
hands `Ports` the placement and `RunCommand` the runtime peers.

## Binding a channel

`ChannelBinder` binds every declared channel's publisher reference
against the project's publishers before the command tree exists. A
declared channel with `run:` gets a `ScriptPublisher`. One without
`run:` whose name the project's publishers include gets a
`PublisherSpec::Integration`. One without `run:` and without a publisher
is bound with a **fault** naming the fix, so the channel still lists in
`dev help deploy` and only `deploy <channel>` refuses; so is one whose
publisher's `takes` (an `ArtifactKind` list; nil for any) excludes what
an accepted target's `PackagerSpec#produces` says it writes (nil when
only running tells: a script, a bare `as-is`). A contributed publisher
the project did not declare is no channel: the binder lists it as
**offered**, which `DeployAllCommand` prints as the usage footer and
refuses `deploy <name>` with. Reaching `Ports::UnknownPublisherError`
after binding is a wiring bug in dev, not a `dev.yml` error.

An integration's publisher is declared on its `Deps::Registry::Entry`:
`publisher:` names the class, `publisher_needs:` the constructor kwargs
taken from the composition context (`project_root`), `channel:` the
channel's name when it differs from the integration's (`rubygems` for
`gem`, `ghcr` for `image`, `brew` for `taps`), and `reached_by:` how a
project reaches it (`Registry::Reach`): by a **pin** of the entry's type
or of one that installs through it (the default), or by **declaration**
of the channel in `dev.yml` (`gh`, whose destination is the project's own
repo and so is never pinned). `Cli::ProjectPublishers` reads the lock's
pins and the manifest's channel names once and hands both to
`Registry.publishers`; `Registry.publisher_reach`, which names the pin a
faulted channel lacks, lists pin-reached entries only. The registry's
consistency test fails on a `*_publisher.rb` no entry wires, on two
entries claiming one channel, and on a wired publisher that does not
declare its own `head_strategy`.

## The verbs' output

A lifecycle verb speaks `Dev::Ui`: a timed **frame** around a stage, a
**spin** for an action under a spinner, a **step** for an action that
owns the terminal, a **confirm** before anything irreversible, **note**
for a formatted line.

The split between spin and step is the stdio contract. A spinner
captures every Ruby-level write and masks stdin while it animates, so
only in-process work or a captured subprocess (`Open3.capture3`, stdin
supplied) may run under one. A child that inherits the terminal — a
`builder:` script, a publisher, anything that may prompt — runs under a
step: nothing captured, its lines and prompts landing as written. The
rule is enforced: a spin owns the thread's terminal (`TerminalOwner`),
and `Lifecycle::Shell#run`, `#pipeline` and `Lifecycle::Gh#stream` claim
the terminal first and refuse under a spin
(`TerminalOwner::UnderSpinnerError`, naming the command and the fix). So
do a prompt, a frame, a step or another spin under a spin. The plain tier
enforces it too, which is where tests catch it.

A frame prefixes dev's own lines with its bar through CLI::UI's
Ruby-level `$stdout` router. A child's lines are never prefixed, in any
tier: a step's builder output sits between the step's name and its `✓`
exactly as the builder wrote it. The first frame turns the router on and
it stays on for the process; with no frame open it prefixes nothing.

Two tiers implement the vocabulary. `bin/dev` picks `Dev::Cli::UiImpl`
(CLI::UI) when stdout is a TTY or `CI` or `CLICOLOR_FORCE` is set, and
`Dev::NoUi` otherwise (a pipe, ai-flow, a runner). `NoUi` prints the same
facts as plain lines with no escape codes: the frame's title, `✓ name`
or `✗ name` per spin, a step's name before and its glyph after.
`NoUi#confirm` answers `nil`, which a caller treats as no, so `--yes` or
`--force` is how a script consents. The plain tier is the contract: a
failed action's reason is in the error that bubbles, not in a rendering.
`deploy` and `release` run inside frames; `build`, `run` and `package` run bare.

The forcing variables are the terminal's, never a reader's. `gh`
honours `CLICOLOR_FORCE` on a pipe too and would colourise the JSON dev
reads, so `Lifecycle::Gh#capture` spawns gh with colour off
(`CLICOLOR_FORCE` and `GH_FORCE_TTY` unset, `NO_COLOR=1`) while
`Gh#stream` leaves the operator's preference alone.

## Dispatch

`Dev::Cli::DispatchResolver` owns the flags `--runner` and `--container`
and the decision table in
[Dispatch resolution](lifecycle.md#dispatch-resolution). Every verb's
`before` hands its dispatch a `VerbInvocation` beside the env; the verb
then runs natively or leaves through a `Dev::Cli::Transport`.

A transport keeps one contract, and `Dispatch::Remote` is its one
caller: `assert_ready!(invocation)` refuses, before anything leaves the
machine, what the transport cannot carry — the Actions runner asks the
invocation `assert_speakable!`, since its `verbs` input is text the job
word-splits, while the container's `docker exec` argv takes any word, so
`dev run … -- "two words"` runs natively and in the container and is
refused only on the way to a runner; `with_workspace(tree)` delivers the
project tree to the host for the block's duration and yields what the
host now holds of it as a `Lifecycle::Workspace`; `run(invocation,
workspace:)` runs the verb there. Each transport delivers its own way:
`Transport::ActionsRunner` builds a `SnapshotSync` over the tree inside
`with_workspace`, which pushes the branch, yields `Workspace::Snapshot`,
and deletes the branch however the block ended; `ActionsRunner#run`
dispatches the generic workflow (`WorkflowRuns`) on the snapshot's
branch and watches the run. `Transport::LocalContainer#with_workspace`
yields the checkout itself as `Workspace::Mounted`; `LocalContainer#run`
is a `docker exec` into the project's container, which `ProjectContainer`
composes with the checkout bind-mounted at its own path and as the
workdir (`BuildContainer#checkout_flags`; the container's shadowenv is
the directory nested under `.shadowenv.d-container/`, which
`ProjectShadowenv` points shadowenv at inside).
The same two steps carry a project command to the container
(`CommandRunner#run_in_container`) and `dev up`'s in-container install
(`ContainerUpCommand`), so no caller constructs a `SnapshotSync` or a
mount of its own. The fan-out `deploy --release V`
(`DeployAllCommand`) takes the same dispatch flags and runs each
channel's deploy as a child invocation.

`build` (`BuildCommand`) owns what "make a target" means, in one method
the other verbs call: `BuildCommand#make(target, stage, builder,
context:)` installs what the target demands of the lock, builds each
target it `depends_on:` by running itself through the
`LifecycleExecutor` (`build <dependency>`, so each dependency dispatches
by its own placement and makes its own edges), then runs the builder.
What a target demands is `Dev::Cli::TargetDemand`'s answer — the
closure's groups, each with the platforms it is consumed at (the
target's own, and along each edge the exporter's), and when the
target's bound placement is an image that image's pin by identity — as
a `Deps::Demand`, which a `Deps::Selection` carries beside
`--group`/`--except` (`--target` is the operator's spelling of the same
ask; the selection restates a target by its word, and the container's
inside install resolves it again). The install itself is
`Dev::Cli::LockInstaller`, the one step `dev deps install` also runs
before its hygiene hooks; it composes the demand's per-group platforms
with the one this side executes into the
`Deps::DependencyTargetSelection` the multi-target integrations fetch
by, asked per pin with the pin's group. `run` and
`package` hold the `build` instance and call `make` in their seams
unless `--no-build` (or a current artifact) skips the build whole. A
check (`CheckVerbCommand`, registered per `ProjectManifest#checks`)
spells `run <target> [<run flags>] [-- <arg>…]` from its argv and runs
the one `run` through the executor.

`run` (`RunCommand`) dispatches by the build's placement as `build`
does, with one more question asked of the same `TargetPlacement`:
`executes?(build)` — the host when it is the build's platform, an image
when `EnvironmentImage#executes?` says its OS is (never a platform the
image merely cross-produces). Its seam is `package`'s shape: the make
unless `--no-build`, then the launcher, both where the dispatch
landed. The verb reads its build from
`ParsedArgs#before_terminator` and forwards `ParsedArgs#trailing` (the
words after `--`) both to the launcher and, behind the terminator again,
in the `VerbInvocation` a remote host runs, with `--no-build` kept
before it.

`release` is split on the same seam. `ReleaseCommand` is the cut — the
git half, the draft, the publish — always native, in the checkout the
verb was typed in; it runs `release <version> <target>`
(`ReleaseBuildCommand`, the unit) per release target through the
`LifecycleExecutor`, and routes the two-word form typed by an operator
to the same unit. The unit dispatches by the build's placement as
`package` does, implies `package` on that host, and puts the artifact
on the release from there (`ReleaseUpload`). What crosses back from a
remote host is the build's fact on the forge (`ReleaseFacts`), never
the artifact: the cut reads every build's fact before dispatching (a
build on at the tag's commit is not dispatched, whichever host put it
there) and again before publishing, in the same `after` whether every
build ran here or none did, and keeps no state of its own — the
release is the record.

## Adding a port implementation

A new builder implements `Lifecycle::Builder` (`fill`, `name`,
`version` — `build` is the port's own: it empties the stage before
`fill`, so no implementation clears a previous build's files); a new
launcher `Lifecycle::Launcher` (`launch` — execute the stage as it
stands, never build it); a new
packager `Lifecycle::Packager` (`package`); a new
publisher `Lifecycle::Publisher` (`publish`, and `head_strategy` — say
whether the destination keeps a pointer `deploy` moves or versions dev
derives the head over; a destination that does neither is a third
strategy to add to `HeadStrategy` first; override `preview` when the
destination has state worth reading before a deploy, so `--dry-run`
reports it; override `owns_release_designation?` when the destination's
head is GitHub's latest designation on the project's releases, so the
cut leaves it to `deploy`; override `accept!` when the destination
installs a tree by rules of its own, so `package` refuses an incomplete
one before it becomes an asset — raise the publisher's own typed error
naming the channel and the gap). A builder, launcher or packager is wired in `Lifecycle::Ports` from a
new `BuilderSpec`, `LauncherSpec` or `PackagerSpec` variant, and nowhere else. An
integration's publisher needs no new spec: set it as `publisher:` on the
integration's registry entry and every project that reaches the entry —
by its pin, or by declaring the channel when the entry says
`reached_by: Reach::Declaration` — gets the channel. The verbs, the
selectors, the dispatcher and the store do not change: they see ports,
builds and channels, never scripts, formats or endpoints.

A publisher obeys [the channel contract](lifecycle.md#the-channel-contract):
read the shipments' archives, never rewrite them; work in the scratch
`deploy` hands it; read its options under the channel's own key and
refuse a missing or malformed one by name before touching an archive;
refuse an archive of the wrong kind before shipping anything; answer
with a `Receipt` whose first line fits a GitHub deployment status.
