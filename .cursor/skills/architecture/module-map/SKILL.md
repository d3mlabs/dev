---
name: module-map
description: >-
  MUST be used when deciding where new dev code lives or which module owns a
  concern — the ownership map of lib/ and the one layering rule.
---

# dev module map

One `lib/`; layers are namespaces pointing one way (ADR-0014): the shell depends
on features and vocabulary, never the reverse — no `Dev::Cli::*` reference outside
`lib/dev/cli/` (the `Dev/ShellReference` cop). A feature is a directory whose
`Accessor` is its only CLI surface. Parenthesised names are `docs/` references.

- **`cli/`** — the shell: `Runner` (composition root), dev.yml parsing and lock
  binding, the command tree and executors, builtins, `FlagVocabulary`,
  `UsagePrinter`. No feature logic. `ui.rb` is the `Dev::Ui`/`NoUi` vocabulary.
- **`deps/`** — Repository resolves, Integration installs, Lockfile serializes,
  the orchestrator coordinates (`deps-architecture.md`). **`lifecycle/`** — build/
  package/deploy/release over `targets:`: builders, packagers, publishers, channels,
  deployments, snapshots, `ShippedWorkflow` (`lifecycle-architecture.md`).
- **`plan/`** — plans ⇄ issues and the plan build driver: `Plan`/`Node`/`State`,
  `GraphReader`, `Orchestrator`, `Store`/`Issues`/`Executor` ports (`GitHubStore`;
  `GithubIssues`; `InProcessExecutor`, `ActionsExecutor`), `NodePass` in a worktree, `Brief`, split.
  **`agent/`** — the ACP client and its policy: `Client`, `Session`,
  `PermissionPolicy`, `ModelSelection`, provider catalogue (`agents.md`).
- **`runner_*`, `runner_family/`, `reach*`, `job_identity/`, `enrolled_runner*`**
  — self-hosted runners: role, user, setup/teardown, status, groups and their
  contracts (`runners.md`); `wsl_*`, `debian_host`, `linux_*` are host facts.
- **`*container*`, `*engine*`, `colima_provisioner`, `prefix_volumes`, `registry_*`**
  — containers and the engine (`containers.md`); **`data_root*`, `cold_root`,
  `cache_ttl`, `disk_usage`** — the data root (`data-root.md`).
- **`settings`, `host_service`, `host_*`, `shell_rc_hook`, `tap_trust`, `brew_env`**
  — per-machine settings (ENV > user > system) and what `dev up` converges
  (`configuration.md`). **`shadowenv_*`, `footprint/`** — activation lisps (`shell.md`).
- **`learnings/`, `skills/`, `coverage/`, `cd/`, `clone/`, `credentials`** — the
  learnings read path; skill materialization (shipped `share/cursor-skills/`, org,
  gem channels); the `dev coverage` gate; `dev cd`, `dev clone`, `dev cred`.

origin: dev#58 architecture pass; rescanned 2026-12-23 (learnings audit)
