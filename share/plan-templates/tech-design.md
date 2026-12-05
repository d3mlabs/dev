## Problem / Opportunity

What is the current situation, and what problem or opportunity does it present?
Why now? Include just enough history for a newcomer to follow.

## Why is this worth solving?

What changes if this succeeds, and for whom?

## Why shouldn't you do this?

Steelman the case against: risks, costs, and what this could break or crowd out.

## Success criteria

How do we know the project is done, and how do we measure that it worked?

## Tripwires

What observations would make us pause, correct course, or reset the project —
and what we'll do when one trips.

## Team

Champion:
Contributors:
Stakeholders:

## Implementation plan

High-level milestones with timelines. The technical "how" belongs in the tech
design below; decomposition into buildable subtasks happens later via /split.

## Tech design

Filled in once the project is accepted and resources are allocated. Empty
sections below mean this plan is still at the brief stage.

### TL;DR

A few lines describing the recommended solution.

### Background

What does a reader need to know to understand the solutions proposed? Current
architecture, constraints, relevant user flows. A high-level design paragraph
and an overall system diagram (mermaid) usually pay for themselves. Skip
anything the brief sections above already cover.

### Scope

What this design must accomplish, and what is explicitly out of scope.

### Key decisions

The most important section. Most projects have a few decisions that are hard
to change and need alignment. One subsection per decision; under it, the
recommendation plus one Rejected entry for every alternative seriously
considered — with the trade-offs that decided it. Repeat the pattern; delete
what does not apply.

#### Decision: <name>

**Recommendation: <solution A>** — why it wins over the alternatives.

**Rejected: <solution B>** — why not, and what it would have bought.

**Rejected: <solution C>** — one entry per alternative considered.

### Rollout

Who has to do what, where, when this lands. A change to a lock-digest input,
a runner contract, a shipped workflow file, or a host-layer convention is one
adopters must act on, and this plan is where that is known first. Answer each:

- What adopters (repos, hosts, runners) have to do when this lands, and the
  command that does it.
- What breaks for an adopter that does nothing, and how they find out — the
  message they see.
- Order: does dev release first, or the adopter PR? Which adopter PRs ship
  with this (link them).

Guidance for the author, in the order the answers come; delete it once they
are written:

1. **Order is a release question, not a merge question.** Every checkout
   runs the released dev, not `main`, and a `dev.yml` or lock is read by
   devs older than the key it just gained — on every host between a release
   and its `dev up`. Say what must be *released* before an adopter can move
   without breaking, and what an adopter on the previous release sees in
   between: a no-op, a warning, or a refusal naming the fix. "Nothing —
   fully backward compatible" is a valid answer; write it out rather than
   leaving the section empty.
2. **A human step is a step.** A release gate, an "every adopter done"
   check, a secret, a repository setting, an App install: each is its own
   subtask, never a sentence inside another one. `/split` then proposes it
   `manual: true`, and `/build --split` holds its dependents until a human
   closes it ([ai-flow `manual:`](https://github.com/d3mlabs/ai-flow/blob/HEAD/docs/commands.md)).
3. **The usual shape** for a change to an artifact every checkout carries
   (the lock, `dev.yml`, a host-layer file):
   1. the feature — reads the old shape, writes the new;
   2. release *(human)*;
   3. one sub-issue per adopter, mergeable in any order;
   4. all adopters done *(human)*;
   5. the cleanup — drops the old-shape reader and refuses the old shape at
      load, naming the remediation (`Lockfile::RetiredBuildLockError` is
      the pattern) — unless the old shape is a legitimate new one, in which
      case say where the un-migrated case surfaces instead.

   Example: the root group rename `group: app` → `project`,
   [dev#778](https://github.com/d3mlabs/dev/issues/778), steps 1–3; its
   cleanup refuses nothing, because `app` is an ordinary group name again
   and an un-relocked lock surfaces as drift naming `dev deps update`.

### Other considerations

Data model, security, performance, observability — anything reviewers should
weigh that is not a key decision.

### Appendix

Links to supporting material: decision log, prior designs, related plans.
