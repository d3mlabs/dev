---
name: stacked-rebase-reads-past-the-markers
description: MUST be used when resolving a rebase that stopped on conflicts because a sibling PR of the same series (one issue split into stacked steps) landed first, or when a resolution's follow-up PR exists only to remove conflict markers.
---

# Stacked rebase: read past the markers

Siblings of one series design the same seam in parallel (two PRs each
adding "the manifest's deprecation note channel"), so the landed one is
the decision and the markers are only where both touched the same line.
Resolve each hunk to the landed sibling's decision, then read every file
git merged cleanly for the second copy of that mechanism — a method,
kwarg, test and doc sentence the markers never pointed at — and remove
it, keeping the sibling's intent on the landed channel; finish with a
marker sweep (`git diff --check`) before handing back.

Wrong:

```text
hunks resolved; DependencyService keeps main's read_manifest notes AND
the branch's manifest_deprecations printed by UpdateDepsCommand
→ `dev deps update` prints every note twice; DECISIONS rejects what
main does
```

Right:

```text
hunks resolved to main; manifest_deprecations, its NoProject override,
the command's print and their tests dropped; the branch's gh note is
asserted through main's lock_all channel; DECISIONS says why the second
channel went; `rg '^(<<<<<<<|=======|>>>>>>>)'` is empty
```

learned-from: dev#857 (fifth step of dev#836) rebased onto dev#860;
dev#864 existed only to remove markers dev#860's rebase left.
date: 2026-12-07
