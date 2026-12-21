# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan hold <ref>`: put the `held` label on an issue — a held
      # node is never run, a held plan holds every node under it.
      class PlanHoldCommand < PlanVerbCommand
        extend T::Sig

        USAGE = "usage: dev plan hold <ref>"

        sig { override.returns(String) }
        def desc
          "Hold an issue: label it `held`, so no driver runs it or the nodes under it"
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

          accessor.hold(ref)
        end
      end
    end
  end
end
