# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan link <n> [<file>] | link <file> [--org] [--parent <ref>] [--blocked-by <ref>]...`:
      # attach a plan file to issue #n, or create an issue from a plan file; either
      # way placed under its parent and behind what it waits on.
      class PlanLinkCommand < PlanVerbCommand
        extend T::Sig

        USAGE = T.let(
          "usage: dev plan link <n> [<file>] | link <file> [#{ORG_FLAG}] [#{PARENT_FLAG} <ref>] [#{BLOCKED_BY_FLAG} <ref>]...".freeze,
          String,
        )

        sig { override.returns(String) }
        def desc
          "Attach a plan file to an existing issue, or create an issue from a plan file"
        end

        # Two forms: an issue to attach to, or a file to create from.
        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<n> [<file>] | <file>"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new("n", desc: "the number of the issue to attach the plan to; its local content is kept until push"),
            Cli::Positional.new("file", desc: "the plan file (default, with an issue: the workspace's sole unlinked plan)"),
          ]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [ORG, PARENT, BLOCKED_BY]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          target, file = args.positionals
          raise Dev::Plan::Accessor::UsageError, USAGE if target.nil? || args.positionals.size > 2

          accessor.link(
            target, file:, org: args.flag?(ORG_FLAG),
            parent: args.value(PARENT_FLAG), blocked_by: args.values(BLOCKED_BY_FLAG),
          )
        end
      end
    end
  end
end
