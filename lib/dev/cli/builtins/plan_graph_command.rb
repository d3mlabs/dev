# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan graph <ref> [--subtree] [--deep] [--check] [--json]` /
      # `dev plan graph --org [--deep] [--check] [--json]`: the plan's DAG
      # read off GitHub — nodes in topological order with state, blockers
      # and links. The ref's *reach* by default (its subtree plus every
      # node it is blocked by, across plans); `--subtree` the subtree
      # alone; `--org` every open plan of the org plans repo as a node.
      class PlanGraphCommand < PlanVerbCommand
        extend T::Sig

        SUBTREE_FLAG = "--subtree"
        JSON_FLAG = "--json"
        CHECK_FLAG = "--check"
        DEEP_FLAG = "--deep"
        USAGE = T.let(
          "usage: dev plan graph <ref> [#{SUBTREE_FLAG}] [#{DEEP_FLAG}] [#{CHECK_FLAG}] [#{JSON_FLAG}] | " \
            "dev plan graph #{ORG_FLAG} [#{DEEP_FLAG}] [#{CHECK_FLAG}] [#{JSON_FLAG}]".freeze,
          String,
        )

        sig { override.returns(String) }
        def desc
          "The plan's DAG read off GitHub: nodes, derived states, blockers, the ready set"
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<ref> [#{SUBTREE_FLAG}] | #{ORG_FLAG}"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "ref", optional: true,
              desc: "any issue — a plan, a sub-plan or a leaf — as n, #n, repo#n, owner/repo#n or URL; a bare n is this repo's",
            ),
          ]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(SUBTREE_FLAG, desc: "the ref's subtree alone, its external blockers shown as waiting"),
            Cli::Flag.new(DEEP_FLAG, desc: "flatten sub-plans: every leaf under the ref, checked at every level"),
            Cli::Flag.new(CHECK_FLAG, desc: "apply the validity rules; exit non-zero on any failure, notices reported"),
            Cli::Flag.new(JSON_FLAG, desc: "print the snapshot as JSON (schema #{Dev::Plan::Snapshot::SCHEMA}) and nothing else on stdout"),
            Cli::Flag.new(ORG_FLAG, desc: "root the graph at every open plan of the org plans repo; takes no ref"),
          ]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          raise Dev::Plan::Accessor::UsageError, USAGE if args.positionals.size > 1

          accessor.graph(
            args.positionals.first,
            subtree: args.flag?(SUBTREE_FLAG),
            json: args.flag?(JSON_FLAG),
            check: args.flag?(CHECK_FLAG),
            deep: args.flag?(DEEP_FLAG),
            org: args.flag?(ORG_FLAG),
          )
        end
      end
    end
  end
end
