---
name: exec-seam-is-stubbed-not-forked
description: MUST be used when testing a method that exec-replaces the process (Kernel.exec behind CommandRunner#exec_into, ContainerEngine#exec_into, ProjectExecutor), or when `dev coverage` reports an exec line uncovered while the suite is green.
---

# An exec seam is stubbed in-process, never proven by a forked child

A test that forks a child and lets it `exec` proves the handover (the
child's status is the command's own) but leaves the exec line uncovered:
coverage is recorded by the process that ran the line, and that process
replaced itself before it could write anything. Assert the seam as an
RSpock interaction on `Kernel.exec` in the test process — the merged env
hash first, then the argv — which is the one true boundary the test may
mock and the only place the line's execution is observable.

## Wrong

```ruby
pid = fork { engine.exec_into(["exit 3"]); exit 99 }
Process.wait(pid)
$?.exitstatus == 3            # green locally; the exec line reads 0 hits
```

## Right

```ruby
engine.exec_into(["echo hi"], env: { "DOCKER_HOST" => "call" })
1 * Kernel.exec({ "DOCKER_HOST" => "call" }, "sh", "-c", "echo hi")
```

Why it stays: nothing in the toolchain can fix it — SimpleCov's child
hooks run at the child's exit, and an exec'd child has no Ruby exit. The
suite cannot catch the gap; `dev coverage` does, after the full suite has
written its report.

learned-from: d3mlabs/dev#987 (ContainerEngine#exec_into covered by a
fork test; the coverage gate red on the one exec line)
date: 2026-12-11
