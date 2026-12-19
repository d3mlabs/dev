---
name: fact-at-the-contracts-grain
description: >-
  MUST be used when a fact read from one party (a lock pin, a digest, a
  recorded version) disagrees with the contract it stands for and the fix
  on the table is to read the fact from somewhere else — the declaring
  project's main, the forge's latest — instead of from the party it is about.
---

# A fact that drifts from its contract is at the wrong grain, not from the wrong source

When a comparison keeps reading as drift where the operator sees none,
the first question is which *part* of the fact moved: its identity or
its detail. A lock at 2.3.9 read a 2.3 `dev.yml` while the pool's pins
were at `v2` — the pin's major *was* the series the adopter's workflows
call; its minor was drift within that series. Two packagings of one
tree differ in digest while the build id is one. In both, the fact was
the right party's and the comparison too fine. Cut the fact to the
contract's grain (the major, the build id) before replacing it with
another party's: a fact read from the declaring project (its `main`, its
newest release) answers for *that* project today, and loses the
adopter's own — the day `main` moves to the next major, every adopter
still calling `@v1` reads tomorrow's contract against today's pool.

Wrong — drop the drifting fact for another party's:

    ref = series_tag(read_version(declaring_repo, "main"))    # the owner's series, not the adopter's

Right — keep the fact, at the contract's grain:

    ref = Series.of(lock.pin(declaring_repo).version).to_s    # the adopter's series: the pin's major

The party whose contract it is keeps the fact; `@ref` or a typed address
is how the *other* party's view is asked for explicitly.

learned-from: dev#1034 / dev#1046 (the lock-pin read was dropped for the declaring project's default-branch major,
then restored at the pin's major), dev#748 (archive digest → build id)
date: 2026-12-15
