# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/cli/command"
require "dev/deps/accessor"
require "dev/deps/local_store"
require "dev/deps/lockfile_store"

module Dev
  module Cli
    module Builtins
      # `dev deps path <target>`: print a locked target's absolute path,
      # read from the lockfile + artifact store (`dev deps path
      # SML-server-linux64`, `dev deps path xcode`). The target is qualified
      # by its integration only when two pins publish the name (`dev deps
      # path ficsit SML-win64`), so the usage spells a synopsis of the two
      # forms rather than positionals in a row. A leaf of the `deps` group.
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
              lockfile: Dev::Deps::LockfileStore.new(dir: project_root).read,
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

        # The target alone, or qualified by its integration: the accessor's
        # grammar (Dev::Deps::Accessor#print_path).
        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<target> | <integration> <target>"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "target",
              desc: "a locked target, as `<dependency>[-<role>][-<platform>]` (SML-server-linux64, xcode, UnrealEngineMac); " \
                "a partial name when it leaves one target",
            ),
            Cli::Positional.new(
              "integration",
              desc: "the pin's integration (#{Dev::Deps::Accessor::INTEGRATIONS.join(", ")}), when two pins publish the target's name",
            ),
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
