# Releasing dev

dev releases itself through its own lifecycle. [`dev.yml`](../dev.yml)
declares two targets and one channel:

| Target | Contents | Formula |
|---|---|---|
| `dev-core` | `bin`, `lib`, `share`, `VERSION`, `LICENSE`, `README.md` | `d3mlabs/d3mlabs/dev-core` |
| `dev` | `deploy/d3mlabs/config.yml` and `Brewfile`, with `README.md` and `LICENSE` | `d3mlabs/d3mlabs/dev` |

Both are published through the tap at
[d3mlabs/homebrew-d3mlabs](https://github.com/d3mlabs/homebrew-d3mlabs),
one formula per target.

## Cut and ship

```bash
dev release                       # 0.8.0 → 0.8.1; `dev release minor`, `dev release 1.0.0` likewise
dev deploy brew --release 0.8.1   # point both formulas at the release's assets
dev deploy gh --release 0.8.1     # move the series tag (`v0`) and latest to the release
```

`dev release` shows the plan (branch, commit, commits since the last tag,
drift from `origin`) and asks to proceed (`--yes` skips). It bumps
`VERSION` and the `Gemfile.lock` line that mirrors it, commits, tags
`v<version>`, pushes, creates the GitHub release as a draft, runs `dev
release <version> <target>` per target — packaged at the tag,
`dev-core-<version>.zip` or `dev-<version>.zip` put on the draft from
the host that packaged it — and publishes the draft with `release.json`.
Nothing is deployed.

A run that failed after the tag was pushed is finished by running it
again: a tag already on `HEAD` resumes at the push, the draft is created
only if missing, a target already on the draft at the tag's commit is
not dispatched again, and one a half-done run left off is released.
Once published, a release is not revised; a wrong one is followed by
the next version.

`dev deploy brew --release <version>` clones the tap into a scratch under
the data root, rewrites each formula's `url` and `sha256` from
`release.json`, renders the install region of each formula that opts in
(`# dev:install` … `# dev:end`: the archive's tree and its `bin/`
executables, so `dev-core.rb` names no file of the archive), commits and
pushes. The rest of a formula — dependencies, resources, caveats — stays
hand-authored in the tap ([the brew channel](lifecycle.md#brew)).
Releases only: a formula points at a release asset, never at a store
file.

`dev deploy gh --release <version>` moves dev's series tag — `v0` while
dev is 0.x, `v1` from 1.0 — to the release's commit and designates it
latest ([the gh channel](lifecycle.md#gh)). What reads the tag is every
adopter's `.github/workflows/dev-lifecycle.yml`: a stub whose job is
`uses: d3mlabs/dev/.github/workflows/dev-lifecycle.yml@v0`, so the
lifecycle job an adopter runs is the one this release shipped with, on
the dev the same release put in the tap. Deploy both channels on every
release; a release deployed to brew alone leaves adopters' jobs on the
previous body with the new dev.

## Roll back

```bash
dev deploy --release 0.8.0        # both channels back to the previous release
```

A rollback is a deploy of the earlier release, to both channels: the
formulas point at 0.8.0's assets again and `v0` moves back to its
commit. Nothing is deleted — 0.8.1 stays a published, immutable release,
reachable by `tag:` — and the hosts follow on their own: a box on its
next job (`d3mlabs/dev/up`) and a workstation on its next `dev up` see
the linked keg past the tap's formula and reinstall dev and dev-core at
the tap's version, where an upgrade alone would have left them where
they were. A lock on a range (`^0`) follows at its next `dev deps
update` ([Series heads](dependencies.md#series-heads)).

## Verify

```bash
brew update
brew upgrade d3mlabs/d3mlabs/dev
dev --help
```

The full verb reference is [Lifecycle](lifecycle.md).
