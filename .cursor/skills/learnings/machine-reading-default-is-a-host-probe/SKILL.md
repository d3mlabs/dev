---
name: machine-reading-default-is-a-host-probe
description: MUST be used when giving a constructor or factory a default that reads this machine — its platform, env, process user, PATH, or the settings layers (`Dev::Settings.new`, `Accessor.new.configured_provider`) — or when a suite is green on CI and red on a laptop (or the reverse) after a deployment config change.
---

# A default that reads the machine is a host probe

A default argument that answers from this machine — `Platform.os`, the
env, the process user, the settings layers — makes every test reaching
it un-injected a different test per machine, green wherever the machine
agrees with CI. Such a default resolves through
`HostProbeGuard.probe("what", inject: "param:") { … }`, so the armed
suite fails on every host naming the seam; a test exercising the default
itself lifts the guard (`allow_host_probes`) and intercepts the boundary.

## Wrong

```ruby
agent_provider: -> { Agent::Accessor.new.configured_provider },
# Reads ~/.config/dev/config.yml and the brew prefix's: nil on CI, the
# org's `cursor` on a laptop with the deployment — 67 tests reached it.
```

## Right

```ruby
agent_provider: -> {
  HostProbeGuard.probe("the settings' agent.provider", inject: "agent_provider:") { Agent::Accessor.new.configured_provider }
},
```

The shape recurs: the platform seams that birthed the guard (three
tests red only on the WSL host), the fixture operator defaulting to the
process user (test-identity-is-named-not-inherited), this settings read.
The tell: a default whose answer you cannot write down without naming a
machine.

learned-from: PR d3mlabs/dev#1111 (the `RunnerHost` agent-provider
default, found while covering its sibling factory for codecov/patch).
date: 2026-12-21
