---
name: remedy-argument-is-on-screen
description: MUST be used when a status or report line names a remedy the operator types (`dev runner unregister <dir>`, `register --dir <dir>`, `grant <repo> --role <address>`), when a value is shown only under a ✗ "as the evidence a red line needs", or when a `~`-relative path is printed on a host where more than one user holds the kind of state it names.
---

# A remedy's every argument is on screen, unambiguous on this host

A line that names a remedy carries, on screen, every value the remedy
takes — on the green line too, since the slot an operator retires is as
often a healthy one — and spells each so it names one thing on this
host: a dir under another user's home is `~<user>/…`, never a bare `~`
that reads as the operator's. A value shown only under a ✗, or one the
operator has to read from a record under `sudo`, is a missing fact of
the panel, not a detail the remedy can ask for.

The shape recurred three issues in a row: every remedy named a verb,
but the scope `unregister <scope>` takes was nowhere in the frame
(dev#1060: title names `org:`/`repo:`); then the dir `unregister <dir>`
and `register --dir` take appeared only on ✗ lines, and `~/actions-runner`
stood for two users' dirs (dev#1065: a `dir:` line per family,
`~runner/…`).

Wrong — the argument as the ✗ line's evidence:

    def slot_names(slots, dirs: false)   # dirs only when red
    display_dir(dir, home)               # "~/…" for whichever home

Right — the argument as a line of its own, the home named:

    clause("dir: #{family_dirs(family)}")                 # every family, green or red
    "~#{user}/#{rest}"                                    # another scanned user's home

The test for a new remedy asserts the argument's line beside it, as
`runner_status_test` pins the `dir:` line under every slot line.

learned-from: dev#1065 (the `dir:` line and `~<user>` display), after dev#1060 (named frame titles) and dev#1038 (every remedy names a verb)
date: 2026-12-17
