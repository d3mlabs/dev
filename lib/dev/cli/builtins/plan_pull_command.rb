# typed: strict
# frozen_string_literal: true

require "dev/cli/builtins/plan_verb_command"

module Dev
  module Cli
    module Builtins
      # `dev plan pull <ref> [--merge] [--org]`: fetch the issue into the local
      # plan. The ref is any form `IssueRef` reads, so a node of another
      # target repo is pulled from this checkout; `--org` makes a bare number
      # the org plans repo's.
      class PlanPullCommand < PlanVerbCommand
        extend T::Sig

        # 3-way merge a diverged local copy instead of refusing.
        MERGE_FLAG = "--merge"
        USAGE = T.let("usage: dev plan pull <ref> [#{MERGE_FLAG}] [#{ORG_FLAG}]".freeze, String)

        sig { override.returns(String) }
        def desc
          "Fetch the issue into the local plan"
        end

        sig { override.returns(T::Array[Cli::Positional]) }
        def positionals
          [
            Cli::Positional.new(
              "ref",
              desc: "the issue, as n, #n, repo#n, owner/repo#n or URL; a bare n is this repo's (#{ORG_FLAG}: the org plans repo's)",
            ),
          ]
        end

        sig { override.returns(T::Array[Cli::Flag]) }
        def flags
          [
            Cli::Flag.new(MERGE_FLAG, desc: "3-way merge a diverged local copy instead of refusing to overwrite it"),
            Cli::Flag.new(ORG_FLAG, desc: "a bare number is the org plans repo's instead of this project's"),
          ]
        end

        private

        sig { override.params(accessor: Dev::Plan::Accessor, args: Cli::ParsedArgs).void }
        def perform(accessor, args)
          ref = args.positionals.first
          raise Dev::Plan::Accessor::UsageError, USAGE unless args.positionals.size == 1 && ref

          accessor.pull(ref, merge: args.flag?(MERGE_FLAG), org: args.flag?(ORG_FLAG))
        end
      end
    end
  end
end
