---
name: foreign-manifest-reads-without-grammar
description: >-
  MUST be used when a file dev writes (release.json, a fact, a deploy
  record, a lock) gains a field another project will read, or when a
  reader of such a file is about to take the producer's `targets:`,
  dev.yml or lock as a parameter.
---

# A manifest read across the repository boundary is read without the producer's grammar

`Manifest::Release.read(dir, targets:)` parses each archive's `build`
against the project's own `targets:` — right for `deploy --release`,
which reads its own release. A consumer reading an upstream's
`release.json` through a `gh` row has no `dev.yml` of the upstream, so
anything it needs from the file must stand on its own (an address, a
version, a list of names), never a key that resolves against
declarations only the producer has. Two consequences for such a field:
it carries its own addressing (an exported pin is `(integration, name,
coordinate, version, targets)`, the coordinate self-describing by kind
through `PackageAddress#to_json_hash`), and its reader is a separate
entry point over the parsed document whose test feeds build names the
test's own declarations do not spell.

Wrong — the consumer parses through the producer's reader:

    Manifest::Release.read(dir, targets: my_targets).archives.flat_map(&:exports)   # UnknownTargetError on every foreign build name

Right — a reader that never touches `build`:

    Manifest::Release.exported_pins(JSON.parse(body))   # the union over archives, each address once

The same holds the other way: a producer never writes into a shared file
something only its own tree can resolve (a path, a group name without
the pins behind it, a target spelled in a grammar the reader lacks).

learned-from: dev#846 (release.json's exports, read by a consumer's gh row — the first field another project reads)
date: 2026-12-07
