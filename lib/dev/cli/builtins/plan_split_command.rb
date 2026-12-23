# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan split <ref> [--dry] [--model <id>]`: decompose a plan into
      # templated nodes — proposed with the agent, staged as draft plan
      # files under `--dry`, applied as sub-issues with their edges.
      class PlanSplitCommand < PlanVerbCommand
        extend T::Sig

        DRY_FLAG = "--dry"
        MODEL_FLAG = "--model"
        USAGE = T.let("usage: dev plan split <ref> [#{DRY_FLAG}] [#{MODEL_FLAG} <id>]".freeze, String)

        sig { override.returns(String) }
        def desc
          "Decompose a plan into templated nodes: stage drafts with --dry, apply them as sub-issues"
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<ref> [#{DRY_FLAG}] [#{MODEL_FLAG} <id>]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [Cli::Positional.new("ref", desc: "the plan to split, as n, #n, repo#n, owner/repo#n or URL")]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(DRY_FLAG, desc: "propose and stage the drafts under .cursor/plans/split/, create nothing"),
            Cli::Flag.new(MODEL_FLAG, takes_value: true, desc: "the agent model for the proposal, over the verb's"),
          ]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          ref = args.positionals.first
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 1 && ref

          accessor.split(ref, dry: args.flag?(DRY_FLAG), model: args.value(MODEL_FLAG))
        end
      end
    end
  end
end
