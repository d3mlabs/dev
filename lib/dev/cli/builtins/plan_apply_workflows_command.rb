# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan apply-workflows <pr> [--dry]`: push the workflow patch a
      # pass left in its comment — what the App identity could not push —
      # onto the PR's head with the operator's credentials, and lift the
      # `workflows-patch` label.
      class PlanApplyWorkflowsCommand < PlanVerbCommand
        extend T::Sig

        DRY_FLAG = "--dry"
        USAGE = T.let("usage: dev plan apply-workflows <pr> [#{DRY_FLAG}]".freeze, String)

        sig { override.returns(String) }
        def desc
          "Push a pass's withheld workflow patch onto its PR as you, and lift `workflows-patch`"
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<pr> [#{DRY_FLAG}]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [Cli::Positional.new("pr", desc: "the PR, as n, #n, repo#n, owner/repo#n or its URL; a bare n is this repo's")]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [Cli::Flag.new(DRY_FLAG, desc: "print the files the patch touches and the patch; push nothing")]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          pull = args.positionals.first
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 1 && pull

          accessor.apply_workflows(pull, dry: args.flag?(DRY_FLAG))
        end
      end
    end
  end
end
