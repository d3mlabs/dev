# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/cli/command"
require "dev/deps/accessor"
require "dev/deps/local_store"
require "dev/deps/lockfile_service"

module Dev
  module Cli
    module Builtins
      # `dev deps path <integration> …`: print a locked artifact's absolute
      # path, read from the lockfile + artifact store (e.g. `dev deps path
      # ficsit <mod> <platform>`). The grammar is one form per integration,
      # so the usage spells a synopsis rather than positionals in a row. A
      # leaf of the `deps` group.
      class DepsPathCommand < BuiltinCommand
        extend T::Sig

        # Builds the accessor over a project's lockfile (the project root is a
        # per-call value, so the collaborator arrives as a factory).
        AccessorFactory = T.type_alias do
          T.proc.params(project_root: Pathname).returns(Dev::Deps::Accessor)
        end

        sig { params(accessor_factory: AccessorFactory).void }
        def initialize(
          accessor_factory: ->(project_root) {
            Dev::Deps::Accessor.new(
              lockfile: Dev::Deps::LockfileService.new(dir: project_root).read,
              store: Dev::Deps::LocalStore.new,
            )
          }
        )
          super()
          @accessor_factory = accessor_factory
        end

        sig { override.returns(String) }
        def desc
          "Print a locked artifact's path"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Environment
        end

        # One form per integration: the accessor's grammar (Dev::Deps::Accessor#path).
        sig { override.returns(T.nilable(String)) }
        def synopsis
          "ficsit <mod> <platform> | xcode | gh <name> | steam <name> | egs <name> | wwise <name>"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new("mod", desc: "a Satisfactory mod the lock pins (ficsit)"),
            Cli::Positional.new("platform", desc: "one of the mod's locked platforms, e.g. Windows or LinuxServer"),
            Cli::Positional.new("name", desc: "a locked artifact's name as dependencies.rb declares it (gh, steam, egs, wwise)"),
          ]
        end

        # A lockfile query, not a dependency consumer: it reads where the
        # locked artifact lives and nothing else. The install stamp is
        # per-checkout, so a fresh checkout over an already-populated store
        # (an agent's persistent workspace, a second worktree) is "never
        # installed" while every artifact is present — and in CI the guard
        # would refuse the lookup with a provisioning nag instead of answering.
        # Scripts call this path from hooks that must not flap on stamp state;
        # a genuinely missing artifact still fails honestly in the accessor.
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          @accessor_factory.call(context.project!.root).print_path(args.positionals)
        end
      end
    end
  end
end
