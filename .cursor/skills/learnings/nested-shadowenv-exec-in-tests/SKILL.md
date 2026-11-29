---
name: nested-shadowenv-exec-in-tests
description: >-
  MUST be used when a test spawns bin/dev (or anything that runs
  `shadowenv exec --dir <other dir>`) as a child of the test process, or
  when such a child dies with `cannot load such file -- sorbet-runtime`
  while the same command works from a terminal.
---

# A child `shadowenv exec` reverts the test process's activation

`dev test` runs under the dev checkout's shadowenv: the gems resolve
through the `GEM_HOME`/`GEM_PATH` it exported, and `__shadowenv_data`
records that activation. A child that runs `shadowenv exec --dir
<project>` for a directory with no `.shadowenv.d` (a project command's
`run:` through `CommandRunner`) is told by that record to *undo* the
checkout's activation first — the inner `dev` loses the gem paths and
dies at `require "sorbet-runtime"`, while the outer `sh bin/dev` (which
activates only inside dev's own checkout) ran fine.

Wrong — the entrypoint spawned with the test process's env as it is:

    Open3.capture3({ "PATH" => "#{DEV_ROOT}/bin:#{ENV["PATH"]}" }, "sh", "bin/dev", "check", chdir: project)

Right — the env a terminal would have had, the harness's marks removed
(the activation record, the guard switches, the UI-forcing variables):

    env = {
      "PATH" => "#{DEV_ROOT}/bin:#{File.dirname(RbConfig.ruby)}:#{ENV.fetch("PATH")}",
      "__shadowenv_data" => nil,
      Dev::HostProbeGuard::ENV_VAR => nil, Dev::ProvisioningGuard::ENV_VAR => nil,
      "CI" => nil, "CLICOLOR_FORCE" => nil,
    }
    Open3.capture3(env, "sh", File.join(DEV_ROOT, "bin/dev"), "check", chdir: project)

Signature: the outer dev prints its frame, the inner one dies on a gem
require; the same command from a shell in that directory works.
learned-from: dev#755 (the composition seam test: a project command's
script calling `dev build`)
date: 2026-11-29
