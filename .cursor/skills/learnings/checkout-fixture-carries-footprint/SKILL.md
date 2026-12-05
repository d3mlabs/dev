---
name: checkout-fixture-carries-footprint
description: >-
  MUST be used when a test builds a git checkout for a verb that reads the
  tree's cleanliness (`package`, `release`, `deploy`) or runs a working
  verb (`build`, `run`) through the composition root, or when such a test
  fails with "the tree is not clean" / "packaged from a dirty tree" that no
  test step dirtied.
---

# A checkout fixture starts where `dev up` leaves a real repo

Every adopting repo carries dev's gitignore block (`Dev::Footprint`,
written by `dev up` and committed once), so the working verbs are free
to materialize into the checkout: the install inside `dev build`
trusts the project's shadowenv, which writes `.shadowenv.d/.trust-*`.
A fixture that copies files and commits them has no such block, the
build dirties the tree, `package` stamps the artifact dirty, and
`release`/`deploy` refuse — a failure about the fixture's shape, not
the verb under test. The fix is the fixture's: apply the Footprint
before the first commit, never a stricter builder or an ignore of the
one path that happened to show up.

Wrong — commit the copied fixture as it is:

    FileUtils.cp_r(FIXTURE, @project)
    git("add", "."); git("commit", "-q", "-m", "one")

Right — the tree as `dev up` leaves it, then the commit:

    FileUtils.cp_r(FIXTURE, @project)
    Dev::Footprint::Gitignore.new.apply(@project)
    git("add", "."); git("commit", "-q", "-m", "one")

Signature: `dev package`/`release`/`deploy` in a test says the tree is
dirty, `git status` in the temp checkout shows only `.shadowenv.d/`.
learned-from: dev#796 (the install moved into `dev build`; two
checkout fixtures — the runner's and the lifecycle seams' — broke the
same way)
date: 2026-12-05
