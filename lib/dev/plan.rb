# typed: strict
# frozen_string_literal: true

require "dev/settings"
require "dev/host_service"
require "dev/plan/command_line"
require "dev/plan/issue_ref"
require "dev/plan/header"
require "dev/plan/frontmatter"
require "dev/plan/sub_issues"
require "dev/plan/content"
require "dev/plan/github_issues"
require "dev/plan/workspace"
require "dev/plan/templates"
require "dev/plan/prefill"
require "dev/plan/mirror"
require "dev/plan/dispatch_workflow"
require "dev/plan/dispatch"
require "dev/plan/merge_base"
require "dev/plan/merge"
require "dev/plan/body"
require "dev/plan/closure"
require "dev/plan/pull_request"
require "dev/plan/run"
require "dev/plan/state"
require "dev/plan/display_width"
require "dev/plan/state_column"
require "dev/plan/terminal_row"
require "dev/plan/edge"
require "dev/plan/node"
require "dev/plan/plan"
require "dev/plan/store"
require "dev/plan/reach"
require "dev/plan/graph_reader"
require "dev/plan/derivation"
require "dev/plan/drift"
require "dev/plan/github_runs"
require "dev/plan/topology"
require "dev/plan/check"
require "dev/plan/checks"
require "dev/plan/snapshot"
require "dev/plan/graph_renderer"
require "dev/plan/github_store"
require "dev/plan/github_pull_requests"
require "dev/plan/provenance"
require "dev/plan/brief"
require "dev/plan/brief_assembler"
require "dev/plan/build_stamp"
require "dev/plan/node_job"
require "dev/plan/driver_job"
require "dev/plan/node_marks"
require "dev/plan/child_dev"
require "dev/plan/node_worktree"
require "dev/plan/node_checkout"
require "dev/plan/worktree_toolchain"
require "dev/plan/node_pass"
require "dev/plan/executor"
require "dev/plan/checkouts"
require "dev/plan/in_process_executor"
require "dev/plan/actions_executor"
require "dev/plan/build_event"
require "dev/plan/orchestrator"
require "dev/plan/split_proposal"
require "dev/plan/split_prompt"
require "dev/plan/node_draft"
require "dev/plan/split_stage"
require "dev/plan/proposed_plan_store"
require "dev/plan/accessor"

module Dev
  # ai-flow: local Cursor plans as the editing UI for canonical GitHub issues.
  # See `dev plan` (Dev::Plan::Accessor) for the command surface.
  #
  # The graph core — Plan, Node, Edge, State, Reach, the Store and Executor
  # ports and the derivation over them (plans#104, *the domain model is
  # dev's*) — requires itself and the standard library alone; GitHubStore,
  # ActionsExecutor and InProcessExecutor are the ports' adapters, the Orchestrator
  # the driver over them, the Accessor the application service,
  # GraphRenderer its terminal view.
  module Plan
  end
end
