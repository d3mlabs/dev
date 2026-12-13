---
name: deps-update-outputs
description: >-
  MUST be used before running `dev deps update` in a checkout whose lock
  you do not mean to change — an A/B of the resolver, a "what would move"
  check, a sibling repo used as a fixture: the verb writes four files, and
  undoing it means restoring all of them.
---

# `dev deps update` writes four files

`dev deps update` writes `deps.lock`, `Gemfile` and `Gemfile.lock`, and in
gem-mode repos the gemspec's `# dev:dependencies` / `# dev:files` regions.
The Gemfile is rendered from `dependencies.rb`, then `bundle lock` solves
it; a bare run (no names) floats every gem, so the lock moves to the day's
newest releases even when `dependencies.rb` did not change. Only
`deps.lock` is the verb's own output; the others are bundler's input and
output, and they land dirty in the tree the same way.

Undoing an experimental run is a `git checkout --` of everything the verb
writes. Copying `deps.lock` back leaves the Gemfile and lock bumped, and
the next `bundle exec` in that checkout fails on gems the lock names but
the machine never installed.

Wrong:

    cp deps.lock /tmp/before.lock
    dev deps update >/dev/null
    diff /tmp/before.lock deps.lock
    cp /tmp/before.lock deps.lock          # Gemfile, Gemfile.lock stay bumped

Right:

    dev deps update >/dev/null
    git diff --stat deps.lock
    git checkout -- deps.lock Gemfile Gemfile.lock '*.gemspec'

A lock diff without writes is `dev deps update --dry`
([d3mlabs/plans#93](https://github.com/d3mlabs/plans/issues/93)); until it
lands, the restore is the caller's. The verb's full statement:
[dependencies.md — `dev deps update`](https://github.com/d3mlabs/dev/blob/HEAD/docs/dependencies.md#dev-deps-update-declaration).

learned-from: an agent A/B-ing dev#1011's resolver refactor against the
`dev`, `ai-flow` and `snappy` primary checkouts restored `deps.lock` by
copy and left both Ruby repos with a floated Gemfile.lock that broke a
second session's `bundle exec`.
date: 2026-12-12
