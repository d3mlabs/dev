---
name: release-identity-is-the-build-id
description: >-
  MUST be used when deciding whether an artifact is already on a release or
  channel (a probe, an idempotent upload, a retry), or when a test comparing
  archive digests across two packagings flakes.
---

# "Is this build on" is answered by build id, never by archive digest

An archive's digest is not the identity of what it holds: `package`
re-archives a current artifact, and Info-ZIP writes each entry's atime
into its UT extra field, so two packagings of the same clean tree at
the same commit differ in bytes (the flake: a retry's probe compared
`sha256` to the fact's and re-uploaded every time). The identity is
the source — the build id, version plus the commit of the clean tree
the artifact was stamped from, already the rule that skips the compile.
A probe asks "is this build on at this id, asset present", not "are these the bytes".

This holds because dev never replaces an asset in place: publishing
commits a release (the forge enforces it under immutable releases, dev
everywhere), and a wrong release is followed by the next version — so
no `--force`, and nothing compares bytes to decide an overwrite. The
root cause (a non-deterministic packager) is left unfixed on purpose: a
deterministic archive, or skipping the re-archive of a current
artifact, is a backlog optimization, not the identity.

Wrong — the fact's digest as the probe:

    fact.archive.sha256 == Digest::SHA256.file(archive).hexdigest   # drifts between packagings

Right — the build id, and the asset's presence:

    fact.archive.build_id == artifact.manifest.build_id && asset_names.include?(fact.archive.name)

In a test, never assert two packagings have equal bytes or digests (`binread ==` passes only while both land in the
same second); assert the content (the unzipped tree) and the build id, or that the destination's bytes equal the
gathered link's.

learned-from: dev#748 (a retry test flaked on a re-archived zip's digest → probe by build id), dev#763 (a release
is never revised in place), dev#1046 (the "current artifact re-archived" seam test compared bytes and flaked in CI)
date: 2026-11-29
