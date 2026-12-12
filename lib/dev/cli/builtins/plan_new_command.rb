# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan new "<title>" [--blank] [--org] [--parent <ref>] [--blocked-by <ref>]...`:
      # create a templated issue (canonical from birth) and the linked local plan,
      # placed under its parent and behind what it waits on as it is born.
      class PlanNewCommand < PlanVerbCommand
        extend T::Sig

        # Scaffold only the H1, no template body.
        BLANK_FLAG = "--blank"
        USAGE = T.let(
          "usage: dev plan new \"<title>\" [#{BLANK_FLAG}] [#{ORG_FLAG}] [#{PARENT_FLAG} <ref>] [#{BLOCKED_BY_FLAG} <ref>]...".freeze,
          String,
        )

        sig { override.returns(String) }
        def desc
          "Create a templated issue and the local plan linked to it"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [Cli::Positional.new("title", desc: "the issue's title, and the plan's H1 (quote it)")]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [Cli::Flag.new(BLANK_FLAG, desc: "scaffold only the H1, no template body"), ORG, PARENT, BLOCKED_BY]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          title = args.positionals.first
          raise Dev::Plan::Accessor::UsageError, USAGE if title.nil? || title.empty? || args.positionals.size > 1

          accessor.new_plan(
            title,
            blank: args.flag?(BLANK_FLAG), org: args.flag?(ORG_FLAG),
            parent: args.value(PARENT_FLAG), blocked_by: args.values(BLOCKED_BY_FLAG),
          )
        end
      end
    end
  end
end
