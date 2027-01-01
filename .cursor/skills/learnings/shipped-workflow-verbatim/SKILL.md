---
name: shipped-workflow-verbatim
description: >-
  MUST be used when adding a workflow dev ships under share/workflows, a
  verb that needs a project to carry one, a step to a shipped workflow's
  job, or a repo-specific value a shipped workflow would otherwise hard-code.
---

# A shipped workflow is a verbatim stub; its body lives in dev at the series tag

A workflow dev ships (`share/workflows/*.yml`) is one file every adopting
project commits at `.github/workflows/<name>`; the verb that needs it
checks the copy through `Lifecycle::ShippedWorkflow`: missing, it refuses
with the `cp` named; under dev's marker line (`# carried from dev
<version> — …`, `Lifecycle::WorkflowMarker`) but not this dev's render,
it refuses as stale naming the version found against the running dev's;
without the marker the copy is the repo's own and runs as it is (dev#1317).
The bytes get there by the `cp` a refusal names (lifecycle stubs) or by
`dev plan init` / `dev fleet init` (`Lifecycle::CarriedWorkflow` refreshes
a copy under the marker, never one without it) — a reviewed, committed write.

What the copy contains is as little as possible: the triggers, the inputs,
the `permissions:` (a called workflow cannot raise them) and one job that
is `uses: d3mlabs/dev/.github/workflows/<name>@v0`. The steps — checkout,
`d3mlabs/dev/up`, the verbs, the artifact, the gc — are the **body**,
committed in dev's own `.github/workflows/` under `workflow_call`; `v0` is
the series tag `dev deploy gh` moves on every release. A body change
reaches every adopter's next job; the stub changes only when the contract
does (an input, a permission), when a re-copy per adopter is the right cost.

Anything that differs per repo — a runner label, a rubygems.org owner —
enters as a `workflow_dispatch` input or a repository variable (`vars.*`)
read in the body's step, never as an edit to the copy. Wrong: a step added
to the stub, or `RUBYGEMS_OWNER: "148200"` pinned into it. Right: the stub
forwards; the body reads `vars.RUBYGEMS_OWNER`, omitting it when unset.

learned-from: dev#609 (verbatim copy, `ShippedWorkflow`); dev#766 (the body
moved behind `@v0` after three re-copy rounds in one month, one adopter
missed, the stale copy failing as a 403); dev#1076 (plan stub mirror); dev#1317
date: 2026-12-20
