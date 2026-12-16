---
name: converged-identity-is-one-name
description: >-
  MUST be used when adding a dev.yml key, a register flag, a record
  fallback or a derivation that names an OS identity dev converges on a
  host (the runner user, the confined identity), or when status or a
  record needs the identity's name from anywhere but its constant.
---

# An identity dev converges is one name on every host

A host identity dev creates (`RunnerUser::DEFAULT_NAME`,
`RunnerRole::Confinement::USER`) is a constant, not a parameter: its
record, its sudoers drop-in, its service env and `dev runner status`'s
reading of them are the same thing on every host only because the name
is. A declaration's need is one bit (`confined: true`); the name is
nobody's to choose. Any knob that renames it — a dev.yml key, a per-host
flag, "what this host's records already name" — is the same shape at a
different level: a second value no declaration in the org uses, whose
records can disagree across a host's slots and then need a tie-break.

Wrong — the name travels, and each stop needs a rule for the others:

    job_identity: ue-builder                        # a repo picks a host's user
    dev runner register --confined-as ue-builder    # the host picks; records disagree
    confinement.user(host_named: records.first)     # a fallback, then an ambiguity error

Right — the constant is read where the name is needed; a record naming
another is drift, not an input:

    RunnerRole::Confinement::USER            # "ai-agent": converged, in env and record
    confined_identity_fact(slot, findings)   # status: "record names X, not ai-agent" → register

A retired spelling carrying a name (`job_identity: <user>`) is read only
when it spells the constant; another value is refused naming the rule.

learned-from: dev#1048 (dev#1039 amended: `--confined-as` dropped after
one iteration), with `--as` for the runner user (dev#1045) and
`job_identity: <user>` (dev#657) as the earlier instances.
date: 2026-12-15
