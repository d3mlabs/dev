---
name: child-dev-is-this-dev
description: MUST be used when a dev verb spawns another dev verb as a subprocess on this machine — a driver running a node's pass, a verb composing another in a child process — or when a child dev reports "unknown command" for a verb the checkout plainly has.
---

# A dev that spawns dev on this machine spawns its own `bin/dev`

A verb that runs another dev verb in a child process spawns this dev's own
`bin/dev` — located as every shipped file is, relative to `__dir__`
(`lib/dev/<module>/` → the repo or libexec root) — never `dev` as PATH
finds it. The verb a checkout is about to dogfood exists in that checkout
alone until a release ships it; PATH's `dev` is the installed release that
predates it, or nothing at all on a machine running dev from a checkout
without an install. The child then runs the code that drove it, and the
shim does the rest: an installed `bin/dev` whose cwd is dev's checkout
re-execs the checkout's under its shadowenv, as it does for any caller.
The exception is a child on another machine — a container, a runner —
where the dev is that side's.

```ruby
# WRONG: whatever `dev` the node repo's PATH finds — the release without the verb
Process.spawn(env, "dev", "plan", "build-node", plan, node, chdir: checkout)

# RIGHT: this dev, spelled once beside the spawn
OWN_DEV = [File.expand_path(File.join(T.must(__dir__), "..", "..", "..", "bin", "dev"))].freeze
Process.spawn(env, *OWN_DEV, "plan", "build-node", plan, node, chdir: checkout)
```

A test injects the command it needs (`dev: [fake_script]`); the default
is the constant, asserted once to be the repo's executable `bin/dev`.

learned-from: dev#1107 (the integration of plans#104's head): the
in-process driver spawned `dev` off PATH, which on the laptop the sub-plan
exists for is the installed release without `build-node` — the same
"which dev runs here" question the `bin/dev` shim already answers for a
caller inside dev's checkout.
date: 2026-12-21
