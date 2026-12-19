---
name: identity-name-is-the-rules-not-the-hosts
description: MUST be used when adding a flag, env key or dev.yml key that names an OS user dev converges (a runner user, a job identity, a confined agent), or when a verb grows a "name it on this host" knob beside a derivation that already reads the name back.
---

# An identity's name is the rule's or the declaration's, never the host's

An OS user dev converges is named once, where every host reads the same
answer: a host rule's constant (`RunnerUser::DEFAULT_NAME`) or a role's
declaration (`job_identity:`), with a readback from host state (the brew
prefix's owner) that recognizes a host already converged. A per-host knob
(`--as <user>`, `--agent-user`) is recorded nowhere, so it names the user
only on a never-converged box and is inert after — and it lets two hosts
of one role disagree about who runs the jobs, which every cross-host
contract (sudoers edges, service env, dispatcher) then has to carry.

Why: the name is read by the jobs' other side — the dispatcher's sudoers
edge, the service env, status on another machine — and a name set at one
terminal reaches none of them; a derivation from state does.

```ruby
# WRONG: the host rule's user, renamed per host; `register --as` and `up --as` are one knob under two spellings
def for_host(ui:, name: nil, ...) = new(name: name || host_name(...), ...)

# RIGHT: the rule's name, the readback recognizing a handed-over host; no knob
def for_host(ui:, ...) = new(name: host_name(prefix:, owner_of:, operator:), ...)
```

A flag that exists today goes with the dev#1045 drop rule: an unknown flag
is refused loudly at the terminal, nothing in a workflow or file spells it,
so no alias release is owed.

learned-from: dev#1045 (dropping `--as` from `up` and `register`), after dev#613 found `--as` inert on a converged host and dev#657 dropped `--agent-user` for the role's `job_identity:` — three times the same knob, retired the same way.
date: 2026-12-15
