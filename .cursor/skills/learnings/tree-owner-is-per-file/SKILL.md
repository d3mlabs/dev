---
name: tree-owner-is-per-file
description: MUST be used when choosing who runs an act over a runner dir or `_work` tree (`rm -rf`, `du`, `chown`) from the dir's owner — `sudo -u <owner>`, `owner_unless_me` — or when printing such a command as a remedy, or when a removal "stops halfway on Permission denied" on a host whose jobs build in a container.
---

# A tree's owner is a per-file fact, not the root's

Who owns a runner dir says nothing about who owns what is under its
`_work`: a build that ran in a container writes its directories under
another uid (`Intermediate/`, `Saved/`), and an `rm -rf` as the root's
owner stops on them halfway — the readback then raises, and the
operator is left with the half. An act over such a tree is chosen from
the tree, not the root: one `find <dir> -not -user <who> -print -quit`
says whether anything is not the actor's, and if so the act is root's
(`sudo rm -rf`), never `sudo -u <owner>`.

Wrong — the owner decides:

    delete = orphan.owner == @operator ? "rm -rf #{dir}" : "sudo -u #{orphan.owner} rm -rf #{dir}"

Right — the tree decides, root when anything in it is foreign:

    foreign = @executor.capture("find", dir, "-not", "-user", @operator, "-print", "-quit")
    delete = orphan.owner == @operator && foreign.empty? ? "rm -rf #{dir}" : "sudo rm -rf #{dir}"

`RunnerTeardown#remove_work_tree` still removes as the dir's owner
(`owner_unless_me`); the readback catches the half-removal, the FIX is
to remove as root when the tree holds foreign files.

learned-from: dev#1065 (an operator's `rm -rf` of a pre-`runner` orphan stopped on container-written files)
date: 2026-12-17
