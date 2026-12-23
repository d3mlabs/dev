---
name: command-dispatch
description: >-
  MUST be used when adding a dev command or changing how bin/dev routes argv —
  global builtins vs project (dev.yml) commands, and the command tree.
---

# dev command dispatch: two roots, one tree

`bin/dev` (sh shim → Ruby) routes argv through two composition roots, one tree:
1. **Global builtins** — `Dev::Cli::GlobalDispatch` runs first when argv's first
   token names a `Dev::Cli::GlobalCatalog` noun (`agent`, `cd`, `clone`, `config`,
   `cred`, `engine`, `learnings`, `skills`, `plan`, `version`), before any dev.yml
   lookup; each owns host- or workspace-global state.
2. **Everything else** — `Dev::Cli::Runner`, project-optional: with a dev.yml,
   yaml commands + project builtins + lifecycle verbs + the catalog; without one,
   `up`, `runner`, the catalog and help/completion, else the no-dev.yml refusal.

Commands are a **tree** under `dev`. Sealed `Dev::Cli::Command`: every shape has
`children`. `BuiltinCommand`, `ProjectCommand`, `OverriddenCommand` run something;
`LifecycleCommand` is a verb derived from `targets:` (before → seam → after via
`LifecycleExecutor`, its `Dispatch` deciding whether the seam runs here or on a
runner); `CommandGroup` is children and nothing to run; a node that heads children
*and* runs bare (`deploy`) is a builtin built with `children:`. `CommandRepository
#resolve` walks argv from the root; a leftover token under a group is not-found; a
resolved group prints usage (`UsagePrinter#print_node`, shared by `help`, `--help`,
`complete`). A noun with verbs is a `CommandGroup` over one leaf class per verb;
accessors expose one public method per verb — never `case args.first`. Global
nouns register in `GlobalCatalog`, project builtins in the Runner.

- `Cli::FlagVocabulary` gates every dev-defined node before `call`: a `-`-prefixed
  arg outside `Command#flags` is refused (exit 2); a builtin forwarding someone
  else's argv opts out with `opaque_args?`. Verb names follow `docs/cli.md`
  "Command vocabulary" (`status` reads, `check` exits, `update` moves).
- Project commands live in dev.yml, never in dev's core; `commands:` parse to
  `children`, merged child by child with a same-named builtin. Lock bindings happen
  at load; an unreadable lock leaves the tree unbound so `dev deps update` stays
  reachable. In dev's own checkout the installed shim execs the checkout's `bin/dev`.

origin: dev#58 architecture pass; rescanned 2026-12-23 (learnings audit)
