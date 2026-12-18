---
name: platform-seam-default-has-its-own-test
description: MUST be used when giving a command or service a constructor default that reaches a platform seam — `runner_user_factory: ->(ui) { Dev::RunnerUser.for_host(ui: ui) }`, `WslRunnerHost.for_host`, a data-root provisioner — or when codecov/patch reads red on exactly that default's line.
---

# A platform-seam default ships with the one test that lets it run

A constructor default that is a lambda is a line only its own call
covers: every test that injects the seam (`runner_user_factory:
->(_ui) { runner_user }`) leaves it at zero, and the 100% patch gate
reads red one CI round later. The same pass that adds the default adds
one test that constructs the command with no injection and intercepts
the probe where HostProbeGuard would refuse it — the default's body
runs, the host is not read.

## Wrong

```ruby
test "the default wiring is discovery widened by the host rule" do
  command = RunnerUnregisterCommand.new(runner_user_factory: ->(_ui) {})  # the default never runs
  command.call(args: no_args, context: context)
end
```

## Right

```ruby
test "the default host rule is RunnerUser.for_host, asked when the completions are read" do
  command = RunnerStatusCommand.new                                   # every default
  candidates = command.completions([])

  Then
  _ * Dev::RunnerDiscovery.new >> Dev::RunnerDiscovery.new(home: Dir.mktmpdir)
  1 * Dev::RunnerUser.for_host(ui: instance_of(Dev::NoUi)) >> nil   # the seam, answered as a Mac
  candidates == []
end
```

The interception is the test's only machine fact: `for_host` under
`DEV_FORBID_HOST_PROBES` raises, so a default-wiring test that forgets
it fails on every host rather than passing on one.

learned-from: PR d3mlabs/dev#1093 (status, grant, unregister each gained
the seam without its test) and commit b1af4a7c (up and register, the
same omission one PR earlier).
date: 2026-12-18
