# typed: strict
# frozen_string_literal: true

require "dev/coverage"
require "dev/engine_resources"
require "dev/lifecycle"
require "dev/runner_role"
require_relative "command"
require_relative "lifecycle_fault"

module Dev
  module Cli
    # The project declaration as dev.yml states it (name, commands, targets,
    # engine sizing), coerced once at the boundary. Immutable —
    # ProjectManifestLoader is the only writer, and it reads the file exactly
    # once. The toolchain is not here: `ruby` / `python` are dependencies
    # declared in dependencies.rb, which only the deps commands read.
    class ProjectManifest < T::Struct
      extend T::Sig

      # The project's package identity (the ecosystem norm — gemspec /
      # package.json / Cargo `name`); not its repo name, which `dev runner
      # register` reads from GitHub.
      const :name, String
      # The project's command tree as declared: runnable commands (with any
      # nested `commands:` as children) and groups.
      const :commands, T::Hash[String, ProjectNode]
      # What the project can build (`targets:`), in declaration
      # order — the first is what bare `build` means. Empty when the project
      # declares none, and then no lifecycle verb exists for it.
      const :targets, T::Hash[String, Lifecycle::TargetDeclaration], default: {}
      # Where the project ships artifacts (`commands: deploy:`'s children),
      # in declaration order — lifted out of `commands` once
      # targets exist, since `deploy` is derived from them. Empty when the
      # project declares none, and then `deploy` does not exist for it.
      const :channels, T::Hash[String, Lifecycle::Channel], default: {}
      # What a release contains (`commands: release:`) — lifted
      # out of `commands` once targets exist, since `release` is derived
      # from them. Nil when the project declares none, and then `release`
      # does not exist for it.
      const :release, T.nilable(Lifecycle::ReleaseTargets), default: nil
      # The checks that run a target (`commands: test:` / `commands: style:`
      # carrying `target:`), verb → the target's name as `dev run` resolves
      # it — lifted out of `commands` once targets exist. Empty when the
      # project declares none; a `test` or `style` without `target:` is a
      # plain command.
      const :checks, T::Hash[String, Lifecycle::TargetPattern], default: {}
      # Why `targets:` — and with it the channels, the release and the
      # checks — could not be read by this dev, when it could not: the
      # four above are then
      # empty, and the lifecycle verbs the declaration implies refuse with
      # this when asked (LifecycleFault). Nil when the lifecycle half read,
      # or when the project declares none.
      const :lifecycle_fault, T.nilable(LifecycleFault), default: nil
      # The engine floor this project's build was tuned for (`engine:`); nil
      # means the provisioner's defaults and no check.
      const :engine, T.nilable(Dev::EngineResources::Hint), default: nil
      # The runner roles this repo states (`runner_roles:`), which `dev
      # runner register --role <name>` may enroll: a declaration — name and
      # labels, and optionally a group pinned to this project's own
      # workflows and a job identity — or a reference to another project's
      # declaration (`from:`). Entries, not roles: a declaration's pins bind
      # to the repo and the series at register, a reference is read from
      # the declaring repo then. Empty when the project states none.
      const :runner_roles, T::Hash[String, Dev::RunnerRole::Entry], default: {}
      # The coverage reports `dev coverage` judges a patch by (`coverage:`):
      # the one `dev test` writes over everything when the key is absent,
      # the `reports:` listed with the paths each covers, or none
      # (`coverage: false`), which the verb passes with a note.
      const :coverage, Dev::Coverage::Declaration, default: Dev::Coverage::Declaration::DEFAULT
    end
  end
end
