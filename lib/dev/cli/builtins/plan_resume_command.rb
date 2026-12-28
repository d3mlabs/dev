# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan resume <ref>`: take the `held` and `failed` labels off an
      # issue, whichever it carries, so a driver may run it and the nodes
      # under it again.
      class PlanResumeCommand < PlanVerbCommand
        extend T::Sig

        USAGE = "usage: dev plan resume <ref>"

        sig { override.returns(String) }
        def desc
          "Resume a held or failed issue: lift its `held` and `failed` labels"
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<ref>"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [Cli::Positional.new("ref", desc: "a plan or a node, as n, #n, repo#n, owner/repo#n or URL; a bare n is this repo's")]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          ref = args.positionals.first
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 1 && ref

          accessor.resume(ref)
        end
      end
    end
  end
end
