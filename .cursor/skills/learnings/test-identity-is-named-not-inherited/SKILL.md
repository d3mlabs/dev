---
name: test-identity-is-named-not-inherited
description: MUST be used when a test or fixture derives an identity fact — the operator, an owner, the runner user — from the process running the suite (`Etc.getpwuid`, `ENV["USER"]`, `ME`), or when a status/identity test is green locally and red only on hosted CI.
---

# A test's identities are named, never inherited from the suite's user

The suite runs as three users — `runner` on hosted CI, `ai-agent` on a
self-hosted job, a human locally — so any branch keyed on "is the
operator the runner user" flips with the machine when the fixture
defaults the operator to the process user. A test whose outcome turns
on who the operator is relative to a host rule names both explicitly
(`host_identity("runner")` with `operator: "human"`, or
`operator: "runner"` to be the job); the process user is only ever an
input to a test *about* this process's own identity (file ownership).

## Wrong

```ruby
executor = CannedStatusExecutor.new(probe_results: { as_runner("gh", "auth", "status") => true })
status = build_status(executor: executor, host_identity: host_identity("runner"))
# operator defaults to ME: the sudo-form cans match as ai-agent, and
# never on hosted CI, where ME == "runner" and the probe goes bare.
```

## Right

```ruby
status = build_status(executor: executor, host_identity: host_identity("runner"), operator: "human")
```

Root cause: `build_status` in `test/dev/runner_status_test.rb` defaults
`operator:` to `ME` so Mac tests (operator is the runner user) read
naturally; under a host rule that default is a hidden machine fact. The
fix is the fixture's — require `operator:` whenever `host_identity:` is
given — and until it lands, every host-rule test names its operator.

learned-from: dev#1001 (PR d3mlabs/dev#1005 CI red only on hosted CI)
and commit 21c5fad8 (the same collision, Oct 2026).
date: 2026-12-12
