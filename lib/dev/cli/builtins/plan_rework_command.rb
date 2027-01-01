# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan rework <node>`: ask a rework of the node — the `rework`
      # label put on it, a pass on its conflicting or red PR at the next
      # pass of whichever driver derives it (plans#128).
      class PlanReworkCommand < PlanVerbCommand
        extend T::Sig

        USAGE = "usage: dev plan rework <node>"

        sig { override.returns(String) }
        def desc
          "Ask a rework of a node whose PR is conflicting or red: the `rework` label, read by its driver's next pass"
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<node>"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [Cli::Positional.new("node", desc: "a node, as n, #n, repo#n, owner/repo#n or URL; a bare n is this repo's")]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          ref = args.positionals.first
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 1 && ref

          accessor.rework(ref)
        end
      end
    end
  end
end
