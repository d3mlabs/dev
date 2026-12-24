# Coverage

`dev coverage` judges the lines a branch adds or changes against the
coverage report the test suite wrote. A line the suite never ran fails the
gate. Nothing else about the report is judged: the project's total may move
freely, and a line the branch did not touch is never listed. Why the gate
is a builtin over an LCOV report, and what it replaced, is
[ADR-0017](DECISIONS.md#adr-0017--the-patch-coverage-gate-is-a-dev-builtin-over-an-lcov-report).

```sh
dev test        # writes coverage/lcov.info
dev coverage    # judges the branch's lines by it
```

## What it prints

Each added or changed line no test ran prints first, one per line, as
`path:line`. A summary line follows, then one line per report with the
report's line total. The total is the report's: every line it records,
covered over coverable.

```
lib/dev/coverage/gate.rb:41
lib/dev/coverage/gate.rb:42
dev coverage: 38 lines added or changed against origin/main (merge-base 4f1c2a9b0d3e): 30 covered, 2 uncovered, 0 unjudged, 6 not coverable
coverage/lcov.info: 17139/29840 lines (57.4%)
dev: 2 added or changed lines ran under no test (listed above as path:line)
```

The last line is on stderr, and the exit status is 1. With no uncovered
line the summary and the totals print alone, and the exit status is 0.

## What is judged

The patch is the working tree against the base: every line `git diff -U0
<base>` adds or changes, plus every line of an untracked file git does not
ignore. An uncommitted edit is judged the same as a committed one, so the
verdict at a terminal is the verdict the job reaches after the commit.

A line is judged by the report that covers its path:

| the report says | verdict |
|---|---|
| the line ran at least once | covered |
| the line ran zero times | uncovered — the gate fails |
| the file is in the report but the line has no record | not coverable: a comment, a blank, a `sig` block, an `end` |
| the file is not in the report | not coverable: the report's producer filtered it (a test file, a doc) |

A line no report can judge is **unjudged**: its path falls under no
declared scope, or under a scope whose report is not on disk. Unjudged
lines print under their own heading. In a job they fail the gate; at a
terminal they are a note.

```
unjudged — coverage/cpp/lcov.info is missing: run the suite that writes it (exit 1 in CI):
src/engine/physics.cpp:12
```

## The report

The report is LCOV: `SF:<path>` opens a file, `DA:<line>,<hits>` records
one line, `end_of_record` closes the file. simplecov-lcov, llvm-cov and
gcov all write it. A path is read relative to the repository root, whether
the producer wrote it relative (`./lib/x.rb`) or absolute; a record for a
file outside the repository is an error.

Point the producer at `coverage/lcov.info`, the default path. With
simplecov-lcov, in the suite's helper:

```ruby
SimpleCov::Formatter::LcovFormatter.config do |config|
  config.report_with_single_file = true
  config.single_report_path = "coverage/lcov.info"
end
SimpleCov.formatter = SimpleCov::Formatter::LcovFormatter
```

In a Sorbet-typed repo, `sig` blocks read as misses unless the producer
skips them; the `simplecov-sorbet` gem does that.

## Scopes: more than one report

A project whose suites write several reports lists each under
`coverage: reports:` in `dev.yml`, with the paths it covers in gitignore
syntax. A path is judged by the first report whose `covers:` matches it.

```yaml
coverage:
  reports:
    - path: coverage/lcov.info
      covers: [lib/, bin/]
    - path: build/coverage/lcov.info
      covers: [src/, include/]
```

Without the key, one report at `coverage/lcov.info` covers every path.
`covers:` omitted on a report means every path. `coverage: false` declares
the project has no coverage: `dev coverage` prints a note and exits 0.

The key's reference: [dev.yml](dev-yml.md#coverage).

## The base

The lines judged are the branch's against `main`: `origin/main` when the
checkout has it, `main` otherwise. `--base <ref>` names another. The patch
is taken from the merge-base of the ref and `HEAD`, so commits that landed
on `main` since the branch forked are not judged.

```sh
dev coverage --base origin/release/2.4
```

A checkout with neither `origin/main` nor `main` is refused with the fetch
that provides one: `git fetch origin main:refs/remotes/origin/main`.

When the ref shares no history with `HEAD` — a shallow clone of a pull
request's merge commit beside a shallow fetch of `main` — the patch is the
difference between the two trees. For a pull request's merge commit that
is the pull request's changes, so a shallow job needs no history. The
summary names which happened: `(merge-base <commit>)` or `(its tree: no
merge-base with HEAD in this history)`.

## In a job

The CI `test` job runs the gate on pull requests only: `dev test`, then the
shallow fetch of `main`, then `dev coverage`, the last two under
`if: github.event_name == 'pull_request'`. A push to `main` runs the tests
and prints the project total; it has no patch to judge — every commit on
`main` passed the gate as a pull request — and a shallow checkout's
`origin/main` cannot be fetched forward once another merge lands during
the job.

`dev coverage` knows it runs under GitHub Actions. Each listed line also
goes out as a workflow command, which GitHub renders on the pull request's
diff at the line:

```
::error file=lib/dev/coverage/gate.rb,line=41::uncovered
::error file=src/engine/physics.cpp,line=12::unjudged (coverage/cpp/lcov.info is missing)
```

An unjudged line fails the job. A repository's coverage step is the suite,
then the base, then the gate:

```yaml
- run: dev test
- run: git fetch --no-tags --depth=1 origin main:refs/remotes/origin/main
- run: dev coverage
```

## When it refuses

| message | meaning | do |
|---|---|---|
| `no coverage report at coverage/lcov.info — run \`dev test\` first` | no declared report is on disk | run the suite that writes it |
| `'<ref>' is not a ref in this checkout` | `--base` named something git cannot resolve | fetch it, or name another |
| `neither origin/main nor main is a ref in this checkout` | nothing to judge against | `git fetch origin main:refs/remotes/origin/main`, or `--base <ref>` |
| `dev.yml \`coverage:\` is …` | the key's shape is wrong | see [dev.yml](dev-yml.md#coverage) |
| `… is outside the repository root` | the report records a file outside the checkout | point the producer at the checkout's files |

Every refusal exits 1. The gate never passes silently: a missing report is
a refusal, a missing scope is an unjudged line, and `coverage: false` says
so on the way out.

## Not judged

Branch arms (`BRDA:` records) are read past; only lines are judged. A
Cobertura report is not read.
