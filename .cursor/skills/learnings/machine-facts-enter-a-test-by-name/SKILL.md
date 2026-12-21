---
name: machine-facts-enter-a-test-by-name
description: MUST be used when a constructor, factory or fixture default reads this machine — platform, env, process user, `Dir.home`, PATH, the settings layers — when a test stubs such a default's collaborator, or when a suite is green on one machine and red on another (a laptop, hosted CI, the WSL box).
---

# A fact of the machine enters a test by name, never by default

The suite runs as `runner` on hosted CI, `ai-agent` on a self-hosted
job, and a human on a laptop with its own OS, registered runners and
deployment config. A default that answers from the machine makes every
test reaching it a different test per host, green wherever the host
agrees with CI. The leak has three shapes, each with one fix:

- **A production default reads the machine** (`Platform.os`, the env,
  the settings layers). It resolves through `HostProbeGuard.probe("what",
  inject: "param:") { … }`, so the armed suite fails on *every* host
  naming the seam; a test of the default itself lifts the guard
  (`allow_host_probes`). The tell: a default whose answer you cannot
  write down without naming a machine.
- **A fixture default derives an identity from the process** (`operator:`
  defaulting to `ME`, `ENV["USER"]`). A test whose branch turns on who
  the operator is relative to a host rule names both:
  `host_identity("runner")` with `operator: "human"`. The process user is
  an input only to a test *about* this process's own identity.
- **A stub on a machine-reading default is armed too late.** RSpock arms
  `Then` interactions before `When`, not before `Given`: an object built
  in `Given` with `discovery: RunnerDiscovery.new` scanned `Dir.home`
  before `_ * RunnerDiscovery.new >> empty_discovery` existed. Build the
  object under test in `When`, or inject the collaborator in `Given`.

```ruby
# WRONG — Given: the real discovery over ~ is already held
command = RunnerStatusCommand.new
# Then, too late: _ * Dev::RunnerDiscovery.new >> empty_discovery

# RIGHT — When, after the interaction is armed
command = RunnerStatusCommand.new
```

learned-from: dev#1001 / PR d3mlabs/dev#1005 (fixture operator, red on
hosted CI only); PR d3mlabs/dev#1111 (`RunnerHost` agent-provider default,
67 tests); PR d3mlabs/dev#1114 (status/grant built in Given, red on a
laptop with a registered runner); the WSL reds that birthed `HostProbeGuard`.
date: 2026-12-21
