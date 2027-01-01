# Configuration

dev ships org-blank. Everything org-specific — which plans repo, which
knowledge repo, which formula to self-update — is a setting, and an org
delivers its settings through a deployment formula in its tap.

## Settings

Each key resolves through three layers, highest precedence first:

1. **Environment variable** — `DEV_PLANS_REPO`, `DEV_KNOWLEDGE_REPO`,
   `DEV_DEPLOYMENT_FORMULA`, `DEV_CONTAINER_ENGINE`, `DEV_DEFAULT_ORG`,
   `DEV_ENGINE_RESOURCES`, `DEV_LIFECYCLE_RUNNER`, `DEV_PLAN_RUNNER`,
   `DEV_PLAN_DRIVER_RUNNER`, `DEV_PLAN_DRIVER`, `DEV_PLAN_JOBS`,
   `DEV_PLAN_WATCH_TICK`, `DEV_PLAN_SPLIT_HOLD`, `DEV_AGENT_PROVIDER`,
   `DEV_AGENT_MODELS_DEFAULT`.
2. **User file** — `~/.config/dev/config.yml` (or
   `$XDG_CONFIG_HOME/dev/config.yml`).
3. **System file** — `<brew prefix>/etc/dev/config.yml`, installed by the
   org's deployment formula.

A missing file is an empty layer. A key unset everywhere turns its feature
off.

| Key | Meaning |
|---|---|
| `plans_repo` | `owner/repo` for `dev plan --org`. |
| `knowledge_repo` | `owner/repo` of the org learnings repo. |
| `deployment_formula` | The formula `dev up` upgrades, e.g. `d3mlabs/d3mlabs/dev`. |
| `container_engine` | `docker` to use bare docker with whatever daemon the CLI's context reaches, instead of the engine dev provisions. |
| `engine_resources` | `enforce` (default) fails a containerized command on an engine smaller than the repo's `engine:` hint; `warn` prints it and continues. |
| `default_org` | The org a bare `dev clone <repo>` expands under. |
| `lifecycle.runner` | The runner label a lifecycle verb dispatches to when this machine is not the build's environment. |
| `plan.runner` | The runner label `dev plan build` dispatches a node's pass to: the build label of ai-flow's `agent` role, `ai-build`. A label names a role, not an owner's pool — a repo receives nodes when a pool of that role lists it in its `repos:`, whoever owns the repo. Unset: a dispatched build refuses and names `--local`. |
| `plan.driver` | The GitHub login a plan driver on this machine drives as ([plans#139](https://github.com/d3mlabs/plans/issues/139#key-decisions), *identity is declared*): the identity `dev plan build <ref>` claims an unowned plan for, the one compared against each node's assignees to decide what this machine starts, and the `driver` input of every dispatch, written in the node's ⏳/✅ comment as `🪪 Driver` beside `Requested by`. Unset: the token's login — a laptop's `gh` login is the identity it already writes as, so a laptop declares nothing. Unset under a token with no user login (a job's App installation token) or under a `[bot]` login, which GitHub cannot assign, `build`, `open` and a dispatched pass refuse before anything is written, naming the setting and its three layers. A deployment that runs ticks sets it to `d3mlabs-buildhost` in the system file — the org's build user, the one identity a plan is handed to so the org's relays drive it; no host stores a login for it, and the claim on the pool is written by the App token, as every other mark is. A fact of the machine and its token, never a checkout's `dev.yml`. |
| `plan.driver_runner` | **Deprecated, dropped next release** (plans#139): the pool a sub-plan's driver was dispatched to. A sub-plan is now derived from its nodes and never started, so nothing reads the key; set anywhere, `dev config list` marks it `unused` and `dev plan build`/`open` say so once — remove it (or unset `DEV_PLAN_DRIVER_RUNNER`). |
| `plan.jobs` | This machine's cap on how many node passes `dev plan build --local` runs at once — a positive count; anything else is refused at load. Unset: no cap, every ready node runs as it becomes ready. `--jobs N` on one build wins over it. A fact of the machine, so the user file's, not the deployment's. |
| `plan.watch_tick` | The seconds a watching plan driver on this machine waits between re-derivations while something moves: `dev plan build --watch` (and `--local`, which implies it) re-reads the plan off GitHub and says every node's state again this often, whether or not a pass ended, so a PR merged or an issue closed by hand shows on the board within a tick. A positive count of seconds; anything else is refused at load. Unset: `30`. A pass that changed nothing and started nothing doubles the next wait, up to eight ticks; a change brings it back to one. Each pass is one reach read against GitHub's hourly budget per driver, and a driver's reach crosses repos, so the tick is the machine's and its login's — every driver started here reads the one value, whichever checkout it stood in — never a checkout's `dev.yml`. |
| `plan.split_hold` | Whether `dev plan split --apply` puts `held` on a plan whose root lacks it before creating the plan's nodes, so they wait for review until `dev plan build <ref>` lifts it — a re-run's nodes otherwise land in front of a driver ticking on the plan. `true` or `false`; anything else is refused at load. Unset: `true`. `false` leaves the plan as it stands — for a deployment that reviews nowhere. Whether a team reviews before building is the deployment's policy, so the key is dev's, never a checkout's `dev.yml`. |
| `agent.provider` | The ACP agent `dev agent run` drives, by its name in the [provider catalogue](#agent-providers). Unset: no agent to run. |
| `agent.models.default` | The model the agent is set to when neither the caller nor the checkout names one. Set in the system file, it is a model of the deployment's provider and applies only where that provider is in effect. |
| `agent.providers` | A mapping of custom catalogue rows (see below). Not an ENV or `dev config set` key: its value is a mapping, read from the two files. |

Manage the user file with `dev config`:

```bash
dev config list              # every key, its value, and which layer set it
dev config get plans_repo    # exit 1 when unset
dev config set default_org d3mlabs
```

## Agent providers

`dev agent run` is dev's [ACP](https://agentclientprotocol.com) client:
it spawns the configured provider's command as an ACP server over stdio,
opens a session in the checkout it is pointed at, and runs one prompt to
completion ([Agents](agents.md#dev-agent-run)). Which agent that is comes
from configuration alone; dev's code names no vendor, and a test holds
that line.

The catalogue of agents dev can drive ships with dev-core as
[`share/agent-providers.yml`](../share/agent-providers.yml). Each entry
states, per provider:

| Key | Meaning |
|---|---|
| `command` | The argv that starts the agent as an ACP server over stdio. |
| `auth.env` | The environment variable carrying its API key; `null` when the CLI keeps its own login. dev reads the key from the environment only, never from its credential store. |
| `install` | The one line that installs the command on a host — the agent role's install step runs it, and `dev agent run` refuses with it when the command is missing. |
| `default_model` | Optional: the model a session is set to when nothing else names one. Absent, the agent's own default rides. |
| `extensions` | ACP methods beyond the core the agent answers, by capability: `set_model` names the method that selects a model per session (unstable in the spec, so per agent). An agent without it refuses a `--model`. |

A deployment names its provider in its `config.yml` (`agent.provider:
cursor` in [`deploy/d3mlabs/`](../deploy/d3mlabs/config.yml)); the user
file or `DEV_AGENT_PROVIDER` overrides it on one machine. An agent the
catalogue lacks is declared under `agent.providers.<name>` in either
file, with the same keys as a shipped row; a row with a shipped name
replaces that entry:

```yaml
agent.provider: acme
agent.providers:
  acme:
    command: [acme-agent, --acp]
    auth: { env: ACME_API_KEY }
    install: npm install -g @acme/agent
    extensions: { set_model: session/set_model }
```

No agent CLI is a dependency of dev's or a row of the org Brewfile, and
a laptop's `dev up` installs none: the CLI is the agent role's, installed
by the host converge of a machine with the confined identity
([Runners](runners.md#confined-identities)).

## Two formulas

| Formula | Contents |
|---|---|
| `d3mlabs/d3mlabs/dev-core` | The tool: `bin`, `lib`, `share`, `VERSION`, plus the tools dev shells out to (git, gh, ruby, shadowenv). No org content. |
| `<org>/<tap>/dev` | The org's deployment: `depends_on dev-core`, plus a `config.yml` and an optional `Brewfile` installed into `<prefix>/etc/dev/`. |

`brew install d3mlabs/d3mlabs/dev` is the reference deployment; another org
publishes `acme/tap/dev` with the same structure and its own payload.
Formula names are unique per tap, so every org's install line has the same
shape.

Three ways to consume:

- **Org deployment** — `brew install <org>/<tap>/dev`. The org changes its
  config or tooling list by shipping a new formula revision; every machine
  picks it up on its next `dev up`.
- **Individual** — `brew install d3mlabs/d3mlabs/dev-core`, then `dev
  config set` the keys you need.
- **CI / fleet** — set the environment variables in the pipeline or MDM
  profile. They override both files.

### Writing a deployment formula

The d3mlabs formula is the template: `depends_on "d3mlabs/d3mlabs/dev-core"`,
`url` pointing at the `dev-<version>.zip` asset of a dev release, and the
payload installed with `pkgetc.install` so brew preserves local edits
across upgrades. The payload lives in this repo under
[`deploy/d3mlabs/`](../deploy/d3mlabs/).

Two rules:

- `caveats` tells the user to run `dev up`. Installing alone converges
  nothing.
- Never run `brew bundle` or `dev up` from `post_install`. A brew command
  inside a brew install deadlocks on brew's lock.

`config.yml` must name the formula itself under `deployment_formula`; that
is how `dev up` knows what to upgrade.

## Host tooling

An org's `Brewfile`, installed beside `config.yml`, lists tools every
developer machine needs regardless of project. What one project's jobs
need — an agent CLI, say — is that project's own dependency, not the
org's. On every `dev up`, before project provisioning, dev:

1. runs `brew update`;
2. upgrades one formula: the `deployment_formula` setting when set, else
   `dev-core` when brew installed it, else nothing (a source checkout);
3. adopts the deployment's payload: brew keeps an existing file under
   `etc/` across upgrades and installs the fresh one beside it as
   `<name>.default`, so a `config.yml.default` or `Brewfile.default` found
   there replaces the file (the payload is the deployment's; operator
   settings live in the user `config.yml`);
4. runs `brew bundle install` against the Brewfile when one exists.

The step is warn-only: offline machines, failed upgrades and a payload
file the host refuses to move never block project provisioning. Several
`dev up`s at once (a local plan build runs one per node worktree) adopt
the payload once between them; the one that moved it says so. There is
no throttle beyond brew's own
`HOMEBREW_AUTO_UPDATE_SECS`. A deployment fix therefore reaches every
machine on its next `dev up`.

A system `config.yml` that does not set `deployment_formula` draws a
warning on every `dev up`: dev has a deployment but cannot name what to
upgrade.

What goes where:

- `dev-core`'s `depends_on` lists what dev itself needs.
- The Brewfile lists what the org wants beyond that.
- A tool one project needs goes in that project's `dependencies.rb`.

ai-flow is not part of dev's deployment. The d3mlabs Brewfile lists no
agent CLI — the one dev drives is the configured provider's, installed
by the agent role's host converge from the catalogue's `install:` line
([Agent providers](#agent-providers)); ai-flow declares its runner roles
— the labels, the runner group, the pinned workflows, the `ai-agent` job
identity — in its own `dev.yml`. A host
becomes an agent host by `dev runner register --role agent` from an
ai-flow checkout (or `--role d3mlabs/ai-flow:agent` from anywhere); which ai-flow its jobs run is the adopting
project's lock to say, installed by the job's own `dev up`
([Runners](runners.md#what-a-slot-runs)). No setting, Brewfile line or
builtin role in dev names ai-flow; the build host is dev's one builtin
role.

One Brewfile serves both platforms. Homebrew installs a cask that declares
Linux support into the Linuxbrew prefix and skips one that requires macOS
with a warning. Private taps work through `tap` entries; `gh auth login`
must precede `dev up` in that case.

The step runs for the brew prefix's owner only. On a Linux build host that
is the runner user, so the operator's `dev up` there skips it: the jobs
converge it on their next run. In a checkout the skip is silent; outside
one, the summary line says the layer was skipped and whose it is. By
hand, when a job cannot wait, it is `dev up` as the prefix's owner
outside any checkout — `sudo -iu runner dev up`, with the owner's name
(`dev runner status` prints the command when the host is behind); `dev
up` is the upgrade, so there is no `brew upgrade` to type. A checkout's
own pins are the other half: the operator's `dev up` there installs them
through the runner user's brew with one password prompt. See
[Runners](runners.md#linux-the-runner-user).

## dev is live infrastructure

Projects declare no dev version. Every machine runs the latest release from
the tap, and a release keeps reading every project artifact its
predecessors wrote. The build container follows the same rule: the image
contains the toolchain and no dev; the container installs dev at the host's
version on first use. Design notes:
[ADR-0001](DECISIONS.md#adr-0001--dev-is-live-infrastructure).

The contract runs forward as well as back: a `dev.yml` written for the
latest release still `dev up`s under the dev a host has not upgraded yet,
because the one half that grows a grammar, `targets:`, is refused by the
verbs that need it rather than at load ([dev.yml is read by older
devs](dev-yml.md#devyml-is-read-by-older-devs)). The same rule is what
lets dev develop itself: inside dev's own checkout the installed dev `dev
up`s the checkout's lock, then hands every verb to the checkout's `bin/dev`
([Inside dev's own checkout, dev is the
checkout](cli.md#inside-devs-own-checkout-dev-is-the-checkout)).

A tool deployed through its own gh channel is live the same way, one
release at a time: `dev release` cuts an immutable release, `dev deploy
gh` moves the series head to it, and every lock pinning that series
takes the head at its next `dev up` ([Lifecycle: the channel contract](lifecycle.md#the-channel-contract)).
dev's formula is the brew channel's head; a deployed tool's series tag
is the gh channel's.

## Migrating from the monolithic formula

Installs from before the core/deployment split:
`brew uninstall dev && brew install d3mlabs/d3mlabs/dev`.
