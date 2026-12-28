# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_build_command"
require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan open <ref> [--reach]`: the plan on the terminal, to
      # inspect it and act on it by key (plans#133) — a local driver of
      # the ref started paused and the board over it: every node, the
      # findings, the keys, nothing dispatched until `b`. `--reach` is
      # `build`'s; no flag of `open` makes it dispatch — that is `build
      # --local`, so `--local`, `--dry`, `--json`, `--watch` and `--model`
      # are unknown here. Needs a terminal; off one, refuses naming the
      # printing verb, `dev plan graph <ref>`.
      class PlanOpenCommand < PlanVerbCommand
        extend T::Sig

        REACH_FLAG = PlanBuildCommand::REACH_FLAG
        USAGE = T.let("usage: dev plan open <ref> [#{REACH_FLAG}]".freeze, String)

        sig { override.returns(String) }
        def desc
          "Open a plan on the terminal: a paused local driver and the board over it, nothing dispatched until b"
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<ref> [#{REACH_FLAG}]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "ref", desc: "a plan, a sub-plan or a leaf, as n, #n, repo#n, owner/repo#n or URL; a bare n is this repo's",
            ),
          ]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(REACH_FLAG, desc: "open the ref's reach: its subtree plus every node it waits on, across plans, as `build --reach` drives it"),
          ]
        end

        private

        sig { override.returns(T::Boolean) }
        def draws?
          true
        end

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          ref = args.positionals.first
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 1 && ref

          accessor.open(ref, reach: args.flag?(REACH_FLAG))
        end
      end
    end
  end
end
