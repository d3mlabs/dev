---
name: matched-role-is-not-the-contract
description: >-
  MUST be used when `dev runner status` (or any reader of RunnerFamily)
  is about to hold a family's reach, labels or group against the role
  `RunnerRole.for_slot` matched it to, when adding a `RunnerRole::Kind`,
  or when a family reads ✗ from one checkout and ✓ from another with
  nothing changed on GitHub.
---

# A matched role names the family; only a bound declaration is its contract

`RunnerRole.for_slot` matches a slot to a role by pool or by a shared
label — that fixes which family the slot belongs to and what to call it,
nothing more. What a family's reach is held against is the role **bound
at the family's scope**: for an org family, the declaration whose group
carries the pin. A role that is merely at hand under the same name or
labels — a pooled stand-in, a reference (`from:`), tomorrow's alias —
has no such contract, and comparing against it manufactures drift
whose remedy changes nothing. `RunnerStatus#org_contract_absent?` is the
one gate: such a family reads `?` (`ReachFact.unverified`), never ✗.

The roles at hand are a hash by name, so a referencing checkout's
`agent` shadows the declaring project's `agent` even when the recorded
checkout lends it; the gate, not the merge order, is what keeps the org
family honest.

## Wrong

```ruby
return ReachFact.unverified(...) if family.role.pooled?
compare_reach(family.role, org_target, observed, placement)
# a Kind::Referenced role (group: nil) falls to the repo branch of
# expected_reach and "expects any workflow" of a pinned org group
```

## Right

```ruby
return ReachFact.unverified(...) if org_contract_absent?(family.role)
# pooled? || referenced?: a role at hand that owns no org contract
```

Adding a `RunnerRole::Kind` means answering, in `org_contract_absent?`,
whether that kind binds an org group contract.

learned-from: dev#657 (a pooled role judged an org family), dev#999 (a
referenced role judged the declaring project's org family from snappy)
date: 2026-12-12
