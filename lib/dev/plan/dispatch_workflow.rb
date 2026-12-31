# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "../lifecycle/shipped_workflow"
require_relative "mirror"

module Dev
  module Plan
    # The contract of the plan workflow dev ships
    # (`share/workflows/dev-plan.yml`, the stub whose one job calls the body
    # at dev's series tag): the file name a repo carries it under, the
    # marker that makes the repo's copy dev's to update, the inputs a
    # dispatch sends, and the environment the body hands the verb — spelled
    # once here. Unlike the lifecycle stub, this one is written by dev:
    # `dev plan init` mirrors it, and a copy carrying the marker is
    # refreshed on the next `init`.
    class DispatchWorkflow
      extend T::Sig

      FILE_NAME = "dev-plan.yml"
      # The body the stub's one job `uses:` at dev's series tag, in dev's own
      # `.github/workflows/`. It is not at the stub's path, unlike the
      # lifecycle body, because dev adopts its own plan workflow: a driver
      # dispatches FILE_NAME by that one name in every repo, dev included,
      # so dev's `.github/workflows/dev-plan.yml` is the stub `init` wrote.
      BODY_FILE_NAME = "dev-plan-body.yml"
      # The body as the stub's `uses:` spells it before the ref, and as a
      # runner group's admitted-workflows pin names it (`owner/repo/path`):
      # what a fleet owner looks for in the group's `workflows:` when a
      # dispatch sits queued.
      BODY_PATH = T.let("d3mlabs/dev/.github/workflows/#{BODY_FILE_NAME}".freeze, String)
      # The stub's one trigger: what a driver sends, and what a listing of
      # the workflow's runs is narrowed to.
      EVENT = "workflow_dispatch"

      # Ownership marker, the first line of the shipped file: present = a
      # dev-managed mirror `init` may overwrite; absent = repo-owned.
      MARKER = "# mirrored from dev share/workflows/dev-plan.yml — do not hand-edit; run `dev plan init` to update"

      # The `workflow_dispatch` inputs, in the stub's order.
      PLAN_INPUT = "plan"
      NODE_INPUT = "node"
      BASES_INPUT = "bases"
      REQUESTER_INPUT = "requester"
      # The login the driver drives as (plans#139; Dev::Plan::DriverIdentity):
      # beside the requester, so the pass records who started it.
      DRIVER_INPUT = "driver"
      ID_INPUT = "id"
      MODEL_INPUT = "model"
      DRIVER_RUN_INPUT = "driver_run"
      RUNNER_INPUT = "runner"
      # `true` dispatches a rework of the node's PR (dev#1339): the pass on
      # its existing branch rather than a fresh one.
      REWORK_INPUT = "rework"
      INPUTS = T.let(
        [
          PLAN_INPUT, NODE_INPUT, BASES_INPUT, REQUESTER_INPUT, DRIVER_INPUT, ID_INPUT, MODEL_INPUT, DRIVER_RUN_INPUT, RUNNER_INPUT,
          REWORK_INPUT,
        ].freeze,
        T::Array[String],
      )
      # GitHub's ceiling on `workflow_dispatch` input keys — met: the stub
      # declares every one, so the next input retires one first.
      INPUT_LIMIT = 10
      # The one value the rework input takes when set. A string, as every
      # input is: the stub's `if` compares it by text.
      REWORK_SET = "true"

      # What the body's verb step exports for `dev plan build-node` and
      # `dev plan build`: the dispatch, on the environment. The runner label
      # is the job's placement, not the verb's, and is not exported.
      PLAN_ENV = "DEV_PLAN_PLAN"
      NODE_ENV = "DEV_PLAN_NODE"
      BASES_ENV = "DEV_PLAN_BASES"
      REQUESTER_ENV = "DEV_PLAN_REQUESTER"
      # The dispatch's driver, named apart from `DEV_PLAN_DRIVER` — the
      # `plan.driver` setting's override, which is this machine's identity,
      # not the one that dispatched the pass.
      DISPATCH_DRIVER_ENV = "DEV_PLAN_DISPATCH_DRIVER"
      DISPATCH_ID_ENV = "DEV_PLAN_DISPATCH_ID"
      MODEL_ENV = "DEV_PLAN_MODEL"
      DRIVER_RUN_ENV = "DEV_PLAN_DRIVER_RUN"
      REWORK_ENV = "DEV_PLAN_REWORK"
      # Input → the environment variable the body exports it as.
      INPUT_ENV = T.let(
        {
          PLAN_INPUT => PLAN_ENV,
          NODE_INPUT => NODE_ENV,
          BASES_INPUT => BASES_ENV,
          REQUESTER_INPUT => REQUESTER_ENV,
          DRIVER_INPUT => DISPATCH_DRIVER_ENV,
          ID_INPUT => DISPATCH_ID_ENV,
          MODEL_INPUT => MODEL_ENV,
          DRIVER_RUN_INPUT => DRIVER_RUN_ENV,
          REWORK_INPUT => REWORK_ENV,
        }.freeze,
        T::Hash[String, String],
      )

      # The adopter's ai-flow secrets the stub forwards and the body mints
      # the App token from.
      SECRETS = T.let(["AI_FLOW_APP_ID", "AI_FLOW_APP_PRIVATE_KEY"].freeze, T::Array[String])

      # @param root [Pathname] the project root
      sig { params(root: Pathname).void }
      def initialize(root:)
        @root = root
        @shipped = T.let(Lifecycle::ShippedWorkflow.new(file_name: FILE_NAME, root:), Lifecycle::ShippedWorkflow)
      end

      # @return [Pathname] the project's copy
      sig { returns(Pathname) }
      def path
        @shipped.path
      end

      # @return [Pathname] dev's own copy
      sig { returns(Pathname) }
      def source
        @shipped.source
      end

      # The project's copy as `dev plan init` manages it: dev's file,
      # verbatim, owned by whoever holds the marker.
      #
      # @return [Dev::Plan::Mirror]
      sig { returns(Mirror) }
      def mirror
        Mirror.new(path: path, rendered: source.read, marker: MARKER)
      end
    end
  end
end
