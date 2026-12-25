# typed: strict
# frozen_string_literal: true

require_relative "fleet/host"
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
  module Fleet
  end
end
