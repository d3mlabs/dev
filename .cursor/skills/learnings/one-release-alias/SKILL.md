---
name: one-release-alias
description: MUST be used when renaming or removing anything a project reads from dev — a `DEV_*` key a `builder:`/`packager:`/`run:` script reads, a dev.yml key, a flag, a group name, a label set — when dropping such an alias, or when changing a path dev writes in the store.
---

# What a project reads gets a one-release alias; the drop refuses only a spelling that cannot be legitimate

No consumer pins dev (ADR-0001), so a rename reaches every adopter on its
next `dev up`. A name a project *reads* — an env key a script reads, a dev.yml
key, a flag, a group name — keeps its old spelling one release as an alias
that prints the replacement and the drop, then goes. A path dev *wrote* in the
store is not aliased: the docs name it for `rm -rf`; gc reclaims only its own.

When the alias goes, the old spelling is refused at load (naming the
remediation, as `RetiredBuildLockError` does) **only if nothing legitimate
can spell it after the drop**. A spelling valid in the new world (`app` as
an ordinary group) is indistinguishable at load from the real thing, so the
un-migrated case surfaces where the value is compared against its
declaration (drift naming `dev deps update`); the drop's test asserts that.

Why: a silent break on upgrade is what live infrastructure cannot absorb —
the operator did not choose the version that broke them; an alias that never
warns is never removed; a refusal on a legitimate value refuses it too.

```ruby
# WRONG: the key is renamed; cellbound-3d's build script fails under set -u
def for_build(build, stage:) = axes(build).merge(STAGE => stage.to_s)

# RIGHT: both keys for one release; the port reports the read, the verb prints it
STAGE_ALIAS = "DEV_INSTALL" # one release's alias of STAGE; delete with the next release
def for_build(build, stage:) = axes(build).merge(STAGE => stage.to_s, STAGE_ALIAS => stage.to_s)
def deprecations = @source.mentions?(ScriptEnv::STAGE_ALIAS) ? [ScriptEnv.stage_alias_deprecation(script: "builder:")] : []
```

The warning comes through the port owning the contract (`Builder#deprecations`,
`RunnerRoleAliases.warning`), never a class branch in the verb; a script's
read is detected statically (`Lifecycle::ScriptSource`). A declarative input
the user writes (dependencies.rb) is its own port: the parse records the
lines (`Deps::Config#deprecations`) and the one loader on the command path
prints them (`Cli::DependencyService`), so every verb that loads it warns
and none re-detects the keyword.

learned-from: dev#678 (`DEV_INSTALL` → `DEV_STAGE`), after dev#657's and dev#692's aliases — three renames of a read contract in one week; the drop rule from dev#793 (`app` → `project`, dev#778 steps 1–3), where the plan and the tech-design template both assumed a load-time refusal that a legitimate `group :app` ruled out; ADR-0009 is the store half; dev#840 (group `platform:`, ficsit `target:` → `targets:`) for the manifest form.
date: 2026-12-06
