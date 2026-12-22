# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan build-node <plan> <node> [--model <id>] [--local]`: one
      # node's agent pass in this checkout — what the plan workflow's job
      # runs, and what `--local` runs for the operator.
      class PlanBuildNodeCommand < PlanVerbCommand
        extend T::Sig

        MODEL_FLAG = "--model"
        LOCAL_FLAG = "--local"
        USAGE = T.let("usage: dev plan build-node <plan> <node> [#{MODEL_FLAG} <id>] [#{LOCAL_FLAG}]".freeze, String)

        sig { override.returns(String) }
        def desc
          "One node's agent pass: the brief from GitHub, the result a PR or a closed node"
        end

        sig { override.returns(T.nilable(String)) }
        def synopsis
          "<plan> <node> [#{MODEL_FLAG} <id>] [#{LOCAL_FLAG}]"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new("plan", desc: "the plan the node belongs to, as n, #n, repo#n, owner/repo#n or URL"),
            Cli::Positional.new("node", desc: "the node to build; the plan itself for a leaf"),
          ]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(MODEL_FLAG, takes_value: true, desc: "the agent model, over the node's own `Model:` and the verb's"),
            Cli::Flag.new(LOCAL_FLAG, desc: "run outside the plan workflow's job: you are the requester, the bases are the blockers' open PRs"),
          ]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          plan, node = args.positionals
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 2 && plan && node

          accessor.build_node(plan, node, model: args.value(MODEL_FLAG), local: args.flag?(LOCAL_FLAG))
        end
      end
    end
  end
end
