# typed: strict
# frozen_string_literal: true

require_relative "fleet/host"
require_relative "fleet/pinned_project"
require_relative "fleet/admitted_workflow"
require_relative "fleet/pool"
require_relative "fleet/pools_file"
require_relative "fleet/pools_parser"
require_relative "fleet/plan"
require_relative "fleet/role_source"
require_relative "fleet/role_archive_reader"
require_relative "fleet/locked_roles"
require_relative "fleet/no_lock_roles"
require_relative "fleet/repository_visibility"
require_relative "fleet/github_repository_visibility"
require_relative "fleet/planner"
require_relative "fleet/builder"
require_relative "fleet/plan_archive"
require_relative "fleet/enrolled"
require_relative "fleet/diff"
require_relative "fleet/host_verbs"
require_relative "fleet/slot_service"
require_relative "fleet/applier"
require_relative "fleet/deploy_workflow"
require_relative "fleet/wait_window"
require_relative "fleet/group_deployer"
require_relative "fleet/host_runs"
require_relative "fleet/inventory"
require_relative "fleet/publisher"
require_relative "fleet/inventory_reader"
require_relative "fleet/role_declarations"
require_relative "fleet/workflow_demands"
require_relative "fleet/runs_on_lint"

module Dev
  # A fleet (plans#105): the runner pools an owner runs, declared in one
  # pools file and shipped as a plan. The `fleet` built-in builder
  # (Builder) derives the plan from the pools file (PoolsParser →
  # PoolsFile of Pool and Host) joined with the roles the fleet's lock
  # pins (Planner over RoleSource); Plan is the schema both the builder
  # writing it and a host reading it back (`dev runner plan`/`apply`)
  # spell. The shell hands in the lock and store (LockedRoles) and the
  # GitHub boundary (GithubRepositoryVisibility); Lifecycle::Ports binds
  # the builder for a `builder: fleet` target.
  #
  # On a host, the plan is read back from the release archive
  # (PlanArchive) and held against what is enrolled (Enrolled) as a Diff
  # — enroll, amend, retire per family, add, remove, re-pin per group —
  # which `dev runner plan` prints and `dev runner apply` performs
  # (Applier) slot by slot through plans#95's verbs (HostVerbs, bound by
  # the shell) around a drained, stopped slot (SlotService).
  #
  # The deploy (dev#1084) is the `runners` channel (Publisher, one row of
  # Deps::Registry): the plan's runner groups converged at GitHub
  # (GroupDeployer), then one dispatch of the fleet repo's mirrored
  # workflow (DeployWorkflow, written by `dev fleet init`) per joined
  # host (HostRuns), watched for a WaitWindow. The deploy record carries
  # the fleet's Inventory — its pools, their labels and reach — which an
  # adopter's `dev ci lint` reads off `<owner>/fleet` (InventoryReader)
  # to hold its workflows' `runs-on` (WorkflowDemands, a reusable
  # workflow's roles through RoleDeclarations) against the pools
  # reaching it (RunsOnLint, dev#1085).
  module Fleet
  end
end
