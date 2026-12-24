# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan stop <ref> | <dispatch id>`: stop a local driver left
      # building (dev#1161) — the newest build of a ref, or a build by
      # its dispatch id — as Ctrl-C at its watcher would, and print the
      # tally it writes.
      class PlanStopCommand < PlanVerbCommand
        extend T::Sig

        USAGE = "usage: dev plan stop <ref> | <dispatch id>"

        sig { override.returns(String) }
        def desc
          "Stop a detached local build: the newest build of a ref, or a build by its dispatch id; prints its tally"
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<ref> | <dispatch id>"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "ref",
              desc: "a plan or a node as n, #n, repo#n, owner/repo#n or URL — its newest local build; or a dispatch id from `dev plan watch`",
            ),
          ]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          ref = args.positionals.first
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 1 && ref

          accessor.stop(ref)
        end
      end
    end
  end
end
