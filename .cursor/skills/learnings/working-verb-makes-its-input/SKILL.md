---
name: working-verb-makes-its-input
description: >-
  MUST be used when adding a lifecycle verb or a stage a verb consumes
  (a stage, an artifact, a dependency's stage), when a verb is about to
  refuse with "`dev <other verb>` first", or when a project command spells
  two dev verbs in a row (`dev build X && dev run X`).
---

# A working verb makes its input; only a verb shipping from elsewhere refuses it

A verb that acts on a stage or an artifact implies the verb that produces
it, make-like, in the same placement: `run` and `package` build first,
`release <v> <t>` packages first, each skipped only by `--no-build` or a
currency check the data itself answers (`build-id.json`). The one verb that
refuses its input is the one whose input may legitimately be on another
host — `deploy` ships what a store or a release holds — and that reason is
written in DECISIONS, not assumed in a first commit.

Why: a verb that refuses "`dev build X` first" makes every adopter write
that line in every script, and the next layer up (a check declaration's
`depends_on:`) inherits the gap. "Builds only when missing" is worse: a
stage without a stamp cannot say it is current, so "present" means
"possibly stale". When the implied builder's no-change rerun is slow, the
fix is a stamp for that stage, never a special case in the consuming verb.

```ruby
# WRONG: the seam reads a stage it did not make, and refuses when it is absent
def seam(env, context:) = env.launcher.launch(env.target, stage!(env.target), env.args)

# RIGHT: the seam makes its input unless told to trust it, in the one placement
def seam(env, context:)
  env.builder.build(env.target, env.stage) unless env.build_skipped
  env.launcher.launch(env.target, env.stage, env.args)
end
```

learned-from: dev#816 (`run` refused a missing stage from dev#754's first commit — "a project command spells the loop" — never weighed in DECISIONS; cellbound-3d and snappy each carried the build line, and dev#778's check declarations would have too), after `package` (ADR-0013 K4) and `release <v> <t>` (dev#744) had the make-like shape
date: 2026-12-05
