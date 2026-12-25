# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan watch [<ref> | <dispatch id>]`: this machine's local
      # builds — the listing, or the board of one, re-attached from the
      # record its driver writes.
      class PlanWatchCommand < PlanVerbCommand
        extend T::Sig

        USAGE = "usage: dev plan watch [<ref> | <dispatch id>]"

        sig { override.returns(String) }
        def desc
          "List this machine's local builds, or open the board of one: the newest build of a ref, or a build by its dispatch id"
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "[<ref> | <dispatch id>]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "ref", optional: true,
              desc: "a plan or a node as n, #n, repo#n, owner/repo#n or URL — its newest local build; or a dispatch id from the listing",
            ),
          ]
        end

        private

        sig { override.returns(T::Boolean) }
        def draws?
          true
        end

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          raise Dev::Plan::Accessor::UsageError, USAGE if args.positionals.size > 1

          accessor.watch(args.positionals.first)
        end
      end
    end
  end
end
