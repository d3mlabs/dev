# typed: strict
# frozen_string_literal: true

require "rbconfig"
require "stringio"
require "dev/cli/command"
require "dev/cli/flag"
require "dev/version"

module Dev
  module Cli
    module Builtins
      # `dev version` (also `dev --version`) — print this dev's version, one
      # line, nothing else. Global: it answers for the binary, not a project.
      # Machine-readable by design: the host runs it inside a container to
      # decide whether the container's dev needs provisioning at the host's
      # version (ContainerDevProvisioner).
      #
      # `dev version --ruby` prints the Ruby this dev runs on instead — its
      # version and the interpreter's path, one line — so an installed tree
      # can be probed for running on its pinned Ruby (the formula's `test do`,
      # dev#939) without a project.
      class VersionCommand < BuiltinCommand
        extend T::Sig

        RUBY_FLAG = "--ruby"

        # @param out [IO, StringIO]
        sig { params(out: T.any(IO, StringIO)).void }
        def initialize(out: $stdout)
          super()
          @out = out
        end

        sig { override.returns(String) }
        def desc
          "Print this dev's version"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Workflow
        end

        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [Cli::Flag.new(RUBY_FLAG, desc: "print the Ruby this dev runs on (version and interpreter path) instead")]
        end

        # @param args [Cli::ParsedArgs] `--ruby` or nothing
        # @param context [ExecutionContext] unused: the version is the binary's
        # @return [void]
        # @raise [Dev::Version::UnknownVersionError] when this install ships no VERSION file
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          return @out.puts("ruby #{RUBY_VERSION} #{RbConfig.ruby}") if args.flag?(RUBY_FLAG)

          @out.puts Dev::Version.current
        end
      end
    end
  end
end
