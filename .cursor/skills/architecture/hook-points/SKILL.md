---
name: hook-points
description: >-
  MUST be used when adding side-work (links, syncs, renders, gc) to dev up,
  dev deps install, dev plan, or a workflow dev ships — the rules hygiene
  rides by.
---

# dev hook points: hygiene rides, never blocks

`dev up` / `dev deps install` (`Runner#install_locked_deps`) and every
`dev plan` invocation (`Plan::Accessor#run`) double as the refresh points
for agent-facing hygiene: shipped-skill links, gem-skill links, the
knowledge repo cache pull, and the org-invariants render + project link.
There is no separate setup step by design — riding existing commands is
what keeps the artifacts fresh without asking anything of the user.

The host-side counterpart is the end of a job: the shipped lifecycle
workflow ends with `dev cache gc`, `if: always()` — the run is the moment
the store grew, and a box running only dispatches is trimmed by nothing
else. A hygiene step the docs call "typically run by the job" is nobody's
until a shipped workflow carries it (dev#751: a box filled before anyone
ran gc).

Anything added to a hook point must obey both rules:

- **Hygiene must not block correctness.** The hook paths never raise —
  failures warn on stderr and the carrying command proceeds (see
  `GemSkillLinker#link_all`, `Learnings::Synchronizer#sync`); the job-end
  gc is `staleness_exempt?` and runs whatever the verbs concluded.
- **Network on the hot path is bounded and ordered.** The cache pull runs
  inline *before* distribution, capped by a ~2s timeout with a ~30s
  courtesy floor (`Learnings::Cache#refresh_bounded`, constants, not
  settings); on timeout or offline the current cache is served. The rest
  is idempotent, millisecond-scale symlink and render checks. Unbounded
  blocking network belongs only behind an explicit command (`dev
  learnings sync`).

origin: seeded by the dev#58 architecture pass; job-end gc from dev#751
date: 2026-11-29
