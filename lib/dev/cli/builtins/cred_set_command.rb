# typed: strict
# frozen_string_literal: true

require "stringio"
require "dev/cli/command"
require "dev/credential_accessor"

module Dev
  module Cli
    module Builtins
      # `dev cred set <namespace> <key>`: store a credential whose value
      # arrives on stdin (or, at a terminal, through the hidden prompt) —
      # the write leaf of the host-global `cred` group (credentials live
      # under XDG / ~/.config/dev), so it needs no project. The value is
      # never a positional: argv is visible to `ps` and kept by the shell.
      class CredSetCommand < BuiltinCommand
        extend T::Sig

        sig { params(accessor: Dev::CredentialAccessor, input: T.any(IO, StringIO)).void }
        def initialize(accessor: Dev::CredentialAccessor.new, input: $stdin)
          super()
          @accessor = accessor
          @input = input
        end

        sig { override.returns(String) }
        def desc
          "Store a credential, its value read from stdin (or asked hidden at a terminal)"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Workflow
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new("namespace", desc: "the credential's namespace, e.g. an integration's name"),
            Cli::Positional.new("key", desc: "the credential's key within the namespace"),
          ]
        end

        # Host-global: a project's dependency staleness is irrelevant.
        sig { override.returns(T::Boolean) }
        def staleness_exempt?
          true
        end

        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          @accessor.set(args.positionals, input: @input, ui: context.ui)
        end
      end
    end
  end
end
