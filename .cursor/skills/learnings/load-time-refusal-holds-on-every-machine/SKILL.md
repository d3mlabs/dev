---
name: load-time-refusal-holds-on-every-machine
description: MUST be used when adding a check to the dev.yml load path (the composition root's binding, Lifecycle::Closure, a binder or a check over bound placements) that reads anything about the machine loading it — its OS, its platform, a marker, what its store holds — or when a dev.yml valid on one machine fails to load on another.
---

# A load-time refusal holds on every machine the dev.yml loads on

A refusal at load is declaration against declaration (dev.yml against the
lock): true on every machine or none. A fact of the loading machine — its
OS, the platform it produces, the image it was provisioned from, what its
data root holds — never decides one; what depends on it is answered per
target when a verb asks (`TargetPlacement#assert_buildable_here!`), or
derived machine-independently from the declaration (a host-placed
`macos` target lands on the darwin host whichever machine loads it).

Why: one dev.yml is loaded by a Mac, a Linux box and every container of
every image, and a load failure unbinds every target — a Mac-only check
that read this machine's OS would refuse the whole project on a Linux
runner, where that check is simply not built.

```ruby
# WRONG: the loading machine's OS decides what a host-placed target lands on
def environments_of(placement, platform)
  return [Deps::Environment::Host.new(os: @host_os.to_sym)] if placement.is_a?(Placement::Host)
  …
end

# RIGHT: the platform decides, or every host when the target has none
def host_environments(platform)
  oses = platform ? [platform.native_host_os.to_sym] : Deps::Environment::Host::OSES
  oses.select { |os| Deps::Environment::Host::OSES.include?(os) }.map { |os| Deps::Environment::Host.new(os:) }
end
```

Before adding a load-time refusal, ask: would the same dev.yml and lock
pass on a Mac, a Linux host and inside the image's container? If any
input of the check is this machine's, the check belongs to the verb.

learned-from: dev#192 K8 (`TargetPlacement` kept the host half of the capability check off the load path so the editor's macos target loads on the Linux box) and dev#879 (`Cli::DepsPlacementCheck` lands a host-placed target on its platform's host, or on either host for a platform-less one, rather than on the loading machine's OS).
date: 2026-12-09
