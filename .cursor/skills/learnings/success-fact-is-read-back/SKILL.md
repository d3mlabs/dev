---
name: success-fact-is-read-back
description: >-
  MUST be used when writing a rescue that tolerates a competitor or a
  leftover (first writer wins, a best-effort rm_rf, a swallowed non-zero
  exit), or a `{{v}}` note that reports a count of what a step did — the
  shapes under which dev has three times printed success over nothing.
---

# A ✓ reports the fact read back, never the act having run

An act that may lawfully not happen — a rename a concurrent publisher
beat, a removal of a directory another identity owns, a push a spin
swallowed — ends in a readback of the state it was for (`store.tree(key)`,
the forge's listing), and that readback is the verdict: a `{{v}}` line
prints the fact it read, and a missing fact raises naming the path. A
rescue that returns the intended path, or a note that counts what the
step collected (`activated 0 tree bin(s)`), reports the plan as done.

The shape recurred: a spin that swallowed its failure cascaded a tag
that never reached GitHub into a published formula (v0.2.73); a
first-writer-wins rescue dropped a fresh extract and printed `installed
at` over a dir with no marker (dev#958); activation then counted zero
bins from a tree that had just said it had launchers, as ✓ (dev#963).

Wrong — the act's path as the fact:

    rename_into_place(built, destination)   # rescues ENOTEMPTY: first writer wins
    destination                              # whatever it holds
    @ui.note("{{v}} activated #{bins.size} tree bin(s)")   # 0 reads as success

Right — the readback as the verdict, the note from it:

    rename_into_place(built, destination)
    tree(key) || raise(TreeNotPublishedError, "#{destination} does not read as #{key.version} …")
    bin = installed_tree(dep) / "bin"       # raises when the store hands out no tree

Where tolerance is right (a competitor's finished tree), the readback still runs and finds theirs — that is the fact to report.
learned-from: dev#963 (publish readback and the activation refusal), after dev#958 and the v0.2.73 spin
date: 2026-12-11
