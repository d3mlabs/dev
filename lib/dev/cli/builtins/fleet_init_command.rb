# typed: strict
# frozen_string_literal: true

require "dev/cli/command"
require "dev/fleet/deploy_workflow"

module Dev
  module Cli
    module Builtins
      # `dev fleet init`: write the fleet workflow stub dev ships
      # (`.github/workflows/dev-fleet.yml`, Dev::Fleet::DeployWorkflow) into
      # the fleet repo — the job `dev deploy runners` dispatches once per
      # host — and refresh it when a later dev ships a newer one. A copy
      # carrying the marker is dev's to update; one without it is the
      # repo's own, left alone. The write is to the working tree: the
      # diff is the repo's to review and commit. A leaf of the `fleet`
      # group, present in a project with a `builder: fleet` target.
      class FleetInitCommand < BuiltinCommand
        extend T::Sig

        # `init` takes no positional.
        class UnexpectedArgumentError < ArgumentError; end

        sig { override.returns(String) }
        def desc
          "Write or update the fleet workflow stub `dev deploy runners` dispatches on each host"
        end

        sig { override.returns(Command::Category) }
        def category
          Command::Category::Lifecycle
        end

        # @raise [UnexpectedArgumentError]
        sig { override.params(args: Cli::ParsedArgs, context: ExecutionContext).void }
        def call(args:, context:)
          unless args.positionals.empty?
            raise UnexpectedArgumentError, "fleet init takes no argument: got #{args.positionals.map(&:inspect).join(", ")}"
          end

          Dev::Fleet::DeployWorkflow.new(root: context.project!.root).carried.converge(
            ui: context.ui, title: "Fleet workflow stub", created: "commit it so `dev deploy runners` can reach this fleet's hosts.",
            refresh: Dev::Fleet::DeployWorkflow::REFRESH,
          )
        end
      end
    end
  end
end
