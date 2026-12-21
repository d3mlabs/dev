---
name: shipped-workflow-verbatim
description: >-
  MUST be used when adding a workflow dev ships under share/workflows, a
  verb that needs a project to carry one, a step to a shipped workflow's
  job, or a repo-specific value a shipped workflow would otherwise hard-code.
---

# A shipped workflow is a verbatim stub; its body lives in dev at the series tag

A workflow dev ships (`share/workflows/*.yml`) is one file every adopting
project commits byte-for-byte at `.github/workflows/<name>`, and the verb
that needs it checks the copy through `Lifecycle::ShippedWorkflow`:
missing, it refuses with the `cp` named; present but not the bytes this
dev ships, it refuses as stale with the same `cp`. One path, one refusal
shape, and no adopter runs a copy the dispatching dev did not ship. How
the bytes get there is the verb's, never the dispatch's: the lifecycle
stubs by the `cp` a refusal names, the plan stub by `dev plan init` as a
marker-owned mirror (`Plan::Mirror`: a copy whose first line is dev's
marker is refreshed, one without it is the repo's) — the same reviewed,
committed write as `.github/ISSUE_TEMPLATE/plan.md`.

What the copy contains is as little as possible: the triggers, the inputs,
the `permissions:` (a called workflow cannot raise them) and one job that
is `uses: d3mlabs/dev/.github/workflows/<name>@v0`. The steps — checkout,
`d3mlabs/dev/up`, the verbs, the artifact, the gc — are the **body**,
committed in dev's own `.github/workflows/` under `workflow_call`, and
`v0` is the series tag `dev deploy gh` moves on every release. A change to
the body ships with the next release and reaches every adopter's next
job; the stub changes only when the contract does (an input, a
permission), which is when a re-copy per adopter is the right cost.

Anything that differs per repo — a runner label, a rubygems.org owner —
enters as a `workflow_dispatch` input or a repository variable (`vars.*`)
read inside the body's step, never as an edit to the copy and never as a
hard-coded value. Wrong: a step added to the stub, or `RUBYGEMS_OWNER:
"148200"` pinned into it. Right: the stub forwards; the body reads
`vars.RUBYGEMS_OWNER` and omits the field when unset.

learned-from: dev#609 (verbatim copy, `ShippedWorkflow`); dev#766 (the
body moved behind `@v0` after three re-copy rounds in one month, one
adopter missed, and the stale copy's failure was the forge's 403);
dev#1076 (`dev plan init` installs the plan stub as a mirror)
date: 2026-12-20
