---
name: identity-name-is-the-rules-not-the-hosts
description: MUST be used when adding a flag, env key, dev.yml key, record fallback or derivation that names an OS user dev converges (the runner user, the confined identity), or when status or a record needs the identity's name from anywhere but its constant.
---

# An identity dev converges is one name on every host — the rule's constant, never a knob

An OS user dev creates (`RunnerUser::DEFAULT_NAME`,
`RunnerRole::Confinement::USER`) is a constant, not a parameter: its
record, its sudoers drop-in, its service env and `dev runner status`'s
reading of them agree on every host only because the name is one. A
declaration's need is one bit (`confined: true`); the name is nobody's to
choose. A knob that renames it is the same mistake at any level — a
per-host flag (`--as`, `--agent-user`, `--confined-as`), a dev.yml key
(`job_identity: <user>`), a fallback to "what this host's records name" —
a second value no declaration in the org uses, recorded nowhere the
jobs' other side reads (the dispatcher's sudoers edge, the service env,
status on another machine), inert on a host already converged, and a
tie-break waiting to happen when two slots' records disagree.

```ruby
# WRONG: the name travels, and each stop needs a rule for the others
def for_host(ui:, name: nil, ...) = new(name: name || host_name(...), ...)  # register --as / up --as
job_identity: ue-builder                                  # a repo picks a host's user
confinement.user(host_named: records.first)               # a fallback, then an ambiguity error

# RIGHT: the constant, read where the name is needed; host state read back, never asked
def for_host(ui:, ...) = new(name: host_name(prefix:, owner_of:, operator:), ...)
RunnerRole::Confinement::USER                             # "ai-agent": converged, in env and record
confined_identity_fact(slot, findings)                    # status: "record names X, not ai-agent" → register
```

A record naming another user is drift status reports, never an input
`register` honours. A retired spelling carrying a name (`job_identity:
<user>`) is read only when it spells the constant; another value is refused
naming the rule. A flag that exists today goes with the dev#1045 drop rule:
refused loudly at the terminal, nothing in a file spells it, no alias owed.

learned-from: dev#1045 (`--as` dropped from `up` and `register`), dev#1048 (`--confined-as` dropped after one iteration, dev#1039 amended), after dev#613 (`--as` inert on a converged host) and dev#657 (`--agent-user` dropped for `job_identity:`, itself the same knob one level up).
date: 2026-12-15
