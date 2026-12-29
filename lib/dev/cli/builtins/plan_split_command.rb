# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan split <ref> [--apply] [--model <id>]`: decompose a plan
      # into templated nodes — proposed with the agent and staged in the
      # plan's `## Subtasks` with a draft file per node; applied as
      # sub-issues with their edges under `--apply`. `--dry` is the old
      # spelling of the bare verb, kept one release (dev#1262 drops it).
      class PlanSplitCommand < PlanVerbCommand
        extend T::Sig

        APPLY_FLAG = "--apply"
        DRY_FLAG = "--dry"
        MODEL_FLAG = "--model"
        USAGE = T.let("usage: dev plan split <ref> [#{APPLY_FLAG}] [#{MODEL_FLAG} <id>]".freeze, String)

        sig { override.returns(String) }
        def desc
          "Decompose a plan into templated nodes: stage the proposal in its ## Subtasks, apply it as sub-issues with --apply"
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<ref> [#{APPLY_FLAG}] [#{MODEL_FLAG} <id>]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [Cli::Positional.new("ref", desc: "the plan to split, as n, #n, repo#n, owner/repo#n or URL")]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(APPLY_FLAG, desc: "create the staged nodes from the plan's ## Subtasks and its drafts"),
            Cli::Flag.new(DRY_FLAG, desc: "the bare verb's old spelling: propose and stage, create nothing"),
            Cli::Flag.new(MODEL_FLAG, takes_value: true, desc: "the agent model for the proposal, over the verb's"),
          ]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          ref = args.positionals.first
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 1 && ref

          apply = args.flag?(APPLY_FLAG)
          raise Dev::Plan::Accessor::UsageError, "#{DRY_FLAG} is the bare verb — it stages; #{APPLY_FLAG} applies. Give one." if apply && args.flag?(DRY_FLAG)

          accessor.split(ref, apply: apply, model: args.value(MODEL_FLAG))
        end
      end
    end
  end
end
