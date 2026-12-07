---
name: pin-carries-owned-facts
description: >-
  MUST be used when adding a key to a pin's lock entry or an integration's
  metadata — a URL, an id of the forge's, a digest of another file, a
  path — or when an install reads a fact from the lock that the forge
  could answer differently today than it did at lock time.
---

# A pin carries what its publisher owns; a derived fact is recomputed where it is needed

A pin records identity and integrity as the publisher states them —
name, exact version, the `source` the service installs from, a hash per
artifact — and nothing another party can change under it: a forge's
download URL (its opaque version ids and paths are its to rotate), a
digest of the manifest the lock answers (conformance is computed from
the two). Where the bytes are is the integration's question to its forge
at install, asked after the content-cache check so a cached install asks
nothing. A fact stored instead of recomputed is wrong the day its owner
moves, with no change on the adopter's side and no refusal until the
hash check fails after the download.

Wrong — the resolver copies the forge's current URL into the pin and the
install curls it blind:

    facts = artifact.map { |a| { "hash" => a.digest, "link" => a.uri } }     # the forge's layout, frozen
    download(facts["link"], zip)                                           # never asks ficsit.app

Right — the pin holds what the install asks by; the integration asks:

    metadata["targets"] = { "SML-win64" => { "hash" => digest } }           # plus mod_id, version
    return if store.blob(key)                                              # cache first, no request
    download(@forge.download_url(mod_id:, version:, target:), zip)         # the forge answers today

A tool-fetched channel's audit URL (brew's bottle `link`, which brew
fetches and dev never reads) is recorded, not relied on; the rule is
about what an install *reads*.

learned-from: dev#835 (ficsit `link` in the lock, wrong when SMR rotates a version id), dev#784 (a manifest digest in the lock header; conformance computed instead)
date: 2026-12-07
