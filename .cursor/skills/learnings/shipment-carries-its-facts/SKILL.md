---
name: shipment-carries-its-facts
description: >-
  MUST be used when a publisher (or the peer provisioning of `run`/`deploy`)
  needs a fact about an archive it ships beyond the bytes — what it was
  built against, its exports, its build id — and is about to read it from
  this host (the lock, the store, dev.yml) instead of the shipment.
---

# A shipment carries its facts; a publisher never reads the host for them

A fact about an archive is a fact of where it came from: a store
artifact's from this checkout's lock and manifest at selection time (the
tree it was packaged from is this one, staleness already refused), a
release's archive from `release.json`, recorded by the releasing host
when its lock was the one the build saw. `Lifecycle::Shipment` is the
one place both sources meet, so a fact a publisher needs goes on the
Shipment (as `provenance` and `exports` do), filled by `DeploySelector`
per source — never read by the publisher from this host, whose lock may
have moved since the release, and never a second code path per source
inside the publisher. The same holds for what the verbs do with a
shipment next (peer provisioning into a runtime): the peers are the
shipment's exports, not a lock walk.

Wrong — the publisher reaches for the host's lock:

    def publish(shipments, ...)
      pins = @lock_store.read.pins.select { |pin| pin.integration == :ficsit }   # this host's lock, not the archive's

Right — the selector puts the fact on the shipment from its source; the publisher reads it:

    Shipment.of_artifact(artifact, exports: @exports.exports(artifact.target))   # store: this lock, now
    Shipment.of_release(entry, ...)                                             # release: entry.exports
    peers = FicsitPeer.of_exports(shipments.flat_map(&:exports))                # same read over both

learned-from: dev#846 (exports read from the releasing host's lock into the build's fact, never re-read by a consumer), dev#847 (the ficsit publisher's `.uplugin` peers from `Shipment#exports`, the release's own on the live track)
date: 2026-12-07
