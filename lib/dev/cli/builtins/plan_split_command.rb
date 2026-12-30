# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan split <ref> [--apply] [--model <id>]`: decompose a plan
      # into templated nodes — proposed with the agent and staged in the
      # plan's `## Subtasks` with a draft file per node; applied as
      # sub-issues with their edges under `--apply`. `--dry` — the bare
      # verb's spelling while bare `split` applied — is retired
      # (dev#1262): refused naming what stages and what applies.
      class PlanSplitCommand < PlanVerbCommand
        extend T::Sig

        APPLY_FLAG = "--apply"
        MODEL_FLAG = "--model"
        USAGE = T.let("usage: dev plan split <ref> [#{APPLY_FLAG}] [#{MODEL_FLAG} <id>]".freeze, String)
        # The one-release alias of the bare verb (dev#1260), refused naming
        # what replaced it.
        RETIRED_FLAGS = T.let(
          { "--dry" => "a bare `split` stages the proposal in the plan's ## Subtasks; #{APPLY_FLAG} applies it" }.freeze,
          T::Hash[String, String],
        )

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
            Cli::Flag.new(MODEL_FLAG, takes_value: true, desc: "the agent model for the proposal, over the verb's"),
          ]
        end

        sig { override.returns(T::Hash[String, String]) }
        def retired_flags
          RETIRED_FLAGS
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          ref = args.positionals.first
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 1 && ref

          accessor.split(ref, apply: args.flag?(APPLY_FLAG), model: args.value(MODEL_FLAG))
        end
      end
    end
  end
end
