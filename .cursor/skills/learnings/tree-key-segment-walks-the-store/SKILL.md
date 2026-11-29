---
name: tree-key-segment-walks-the-store
description: >-
  MUST be used when a tree's placement in the store gains or loses a path
  segment (a platform, a host, a variant under the base), when a
  `TreeKey` field starts being set for a pin kind that left it nil, or when
  adding a walker that lists versions under a base (gc, path, doctor).
---

# A tree key's segments are the store's walkers' segments

The store lays a tree out as `<base>/[<platform>/]<version>`, and
`LocalStore#tree_versions(base, platform:)` lists whatever directories sit
at the version level. Placement (`Integration.tree_key`) and every walker
that lists versions must agree on the segments between base and version:
a segment placement adds but a walker does not know about is listed as a
version — and a gc that lists versions to reclaim them removes it whole.

Wrong — the key gains a platform; gc still groups the lock by base alone,
so `tree_versions(base)` returns `linux-x86_64` as a "version" that no pin
locks, and `keep:` is exhausted by real versions before it:

    (acc[key.base] ||= Set.new) << key.version
    ...
    @store.tree_versions(base)        # => ["linux-x86_64", "darwin-arm64"]
    @store.remove_tree(TreeKey.new(base:, version:))   # rm -rf a platform

Right — the walker groups by exactly the segments the key carries, and
asks the store with them, so the only directories it ever lists are
versions:

    (acc[[key.base, key.platform]] ||= Set.new) << key.version
    ...
    @store.tree_versions(base, platform:)
    @store.remove_tree(TreeKey.new(base:, platform:, version:))

When a `TreeKey` field flips from always-nil to sometimes-set for a pin
kind, grep for every caller of `tree_versions`, `remove_orphan_staging`
and `TreeKey.new` outside the integration and give each the field; then
write the test where a sibling segment sits beside the one the walker
owns and assert it is untouched, before trusting the walker on a store.

learned-from: dev#469 (gh per-platform trees; `CacheGc` would have reclaimed a platform directory as a stale version).
date: 2026-11-29
