---
name: verb-follows-the-data
description: >-
  MUST be used when a lifecycle verb composes another verb that may dispatch
  (runs `package`, `build` or `deploy` through the executor) and then reads
  this machine — the store, a file the child wrote — or fails only under a
  remote placement.
---

# A verb follows the data: a stage runs where its input is, only facts cross back

A composed verb (`package`, `build`, `deploy <channel>`) resolves its own
dispatch, so after it returns nothing it produced is known to be on this
machine: the artifact is in the store of the host that packaged (K10).
A parent verb that reads the local store afterwards works only while
every child ran natively, and fails exactly under the placements the
dispatch exists for (a host-placed linux64 from a Mac, a runner-only
environment). Split the parent on the seam `deploy` already has: a
command heading the fan-out and a per-target unit verb, neither asking
which it is. The checkout's part (git state, the confirm, the publish)
stays in the command; what needs the built tree is the unit (`release
<version> <build>`), which dispatches by the target's placement,
implies the child there and finishes there; what crosses back is a fact
the unit wrote at the destination (`<build>-<version>.release.json`,
one per target so parallel hosts never share a write) — never the
bytes. Not a flag on the child's verb (a second reason for `package`
to change), not `--fetch` per child (the round trip, not the fix).

Wrong — the parent assumes the child's output is here:

    @executor.execute(@package, args: [build.name], context:)
    artifact = @store.artifact(build)        # nil when the child dispatched

Right — the parent runs the unit, which runs the child where it lands; the parent reads the destination:

    @executor.execute(@unit, args: [tag.version, build.name], context:)   # dispatches by placement
    entry = @facts.read(tag, build)&.archive   # after every unit, the same whether any ran here

learned-from: dev#744, dev#763 (`release` read the artifact back from the local store after a `dev package` that dispatches → `dev release <version> <build>`, run where the build is placed, one fact per build on the forge)
date: 2026-11-29
