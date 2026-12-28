# typed: strict
# frozen_string_literal: true

require "dev/runner_family/id"
require "dev/runner_group_contract"
require "dev/runner_role"
require_relative "admitted_workflow"
require_relative "pinned_project"
require_relative "plan"
require_relative "pool"
require_relative "pools_file"
require_relative "repository_visibility"
require_relative "role_source"

module Dev
  module Fleet
    # Derives a fleet's Plan from its PoolsFile: each pool's role resolved
    # — a pinned one read from the lock's roles archive (RoleSource), a
    # builtin one dev's own with the pool's labels (RunnerRole.builtin:
    # the build host, the confined agent — no archive read) — then laid
    # out per host (the
    # families each carries, with slots) and per runner group (the
    # selection, and the group's admitted workflows pinned at their
    # projects' series). The generation is the fleet's version with each
    # roles archive's pin.
    #
    # A group's pins are the pools file's (`workflows:` under the group
    # key), never a role's: each `<project>: <path>` entry is pinned at
    # the series tag of the project's version as the lock pins it — or
    # the running dev's, for `dev` — so the plan's `@refs/tags/v1`
    # follows the lock (plans#105, plans#132).
    #
    # What the join refuses, the pools file alone could not: a `role:`
    # the pin's archive lacks, a `workflows:` entry naming a project the
    # lock does not pin, and a public repo selected into a group that
    # admits no workflow, the rule `dev runner register` holds at admit
    # (RunnerGroups#admit!), held here at build so a fleet never ships a
    # plan a host would refuse. The visibility port is asked only for
    # that: a private repo in such a group is the owner's call.
    #
    # The role source, the visibility port and the running dev are fixed
    # for a checkout and so are constructor-owned; the pools file and
    # version are per call.
    class Planner
      extend T::Sig

      # A pool's pinned role could not be read: unpinned project, archive
      # not installed, role not published, not one declaration.
      class RoleUnreadableError < RuntimeError; end

      # A group's `workflows:` entry names a project the lock does not pin.
      class UnpinnedWorkflowProjectError < RuntimeError; end

      # A group's `workflows:` entry names a project pinned at something
      # that is not a version, so no series tag can be derived for it.
      class WorkflowProjectNoSeriesError < RuntimeError; end

      # A public repo is selected into a group that admits no workflow.
      class PublicRepoInUnpinnedGroupError < RuntimeError; end

      # One pool's role, resolved: the role as the plan carries it, and —
      # for a pinned role — the archive pin it was read from.
      class Resolution < T::Struct
        const :role, Plan::Role
        const :pin, T.nilable(Plan::RolePin), default: nil
      end

      # @param roles [RoleSource] where a `role:` and a project's pin are read from
      # @param repositories [RepositoryVisibility] who says whether a repo is public
      # @param dev [PinnedProject] what a `dev:` entry is pinned at; the running dev by default
      sig { params(roles: RoleSource, repositories: RepositoryVisibility, dev: PinnedProject).void }
      def initialize(roles:, repositories:, dev: PinnedProject.running_dev)
        @roles = roles
        @repositories = repositories
        @dev = dev
      end

      # @param pools_file [PoolsFile]
      # @param fleet [String] the fleet repo, "owner/repo"
      # @param version [String] the fleet's VERSION: the generation
      # @return [Plan]
      # @raise [RoleUnreadableError]
      # @raise [UnpinnedWorkflowProjectError]
      # @raise [WorkflowProjectNoSeriesError]
      # @raise [PublicRepoInUnpinnedGroupError]
      sig { params(pools_file: PoolsFile, fleet: String, version: String).returns(Plan) }
      def plan(pools_file, fleet:, version:)
        resolutions = pools_file.pools.to_h { |pool| [pool.id, resolve(pool)] }
        Plan.new(
          generation: generation(fleet, version, resolutions),
          hosts: pools_file.hosts.values.map { |host| host_plan(pools_file, host, resolutions) },
          groups: pools_file.groups.map { |id, pools| group(id, pools, pools_file.workflows_of(id)) },
        )
      end

      private

      # @param pool [Pool]
      # @return [Resolution]
      # @raise [RoleUnreadableError]
      sig { params(pool: Pool).returns(Resolution) }
      def resolve(pool)
        role = pool.role
        case role
        when Pool::Role::Pinned then resolve_pinned(pool, role.address)
        when Pool::Role::Builtin then Resolution.new(role: resolve_builtin(role))
        else
          # simplecov:disable — the sealed role has no third form; T.absurd keeps the static proof.
          T.absurd(role)
          # simplecov:enable
        end
      end

      # @param pool [Pool]
      # @param address [Dev::RunnerRole::Address::Pinned] the pool's `role:`
      # @return [Resolution]
      # @raise [RoleUnreadableError]
      sig { params(pool: Pool, address: RunnerRole::Address::Pinned).returns(Resolution) }
      def resolve_pinned(pool, address)
        read = @roles.read(address)
        declaration = read.declaration
        role = Plan::Role.new(labels: declaration.labels, confined: declaration.confinement.confined?, address: address.at(read.ref))
        Resolution.new(role: role, pin: Plan::RolePin.new(repo: read.repo, version: read.ref))
      rescue RoleSource::RoleError => e
        raise RoleUnreadableError, "pool #{pool}: `#{pool.role}` — #{e.message}"
      end

      # A builtin's role as the plan carries it: the pool's labels, and the
      # confinement the builtin has (RunnerRole.builtin — the build host
      # none, the agent confined). No address: the family id's role
      # segment names it on the host (Plan::Family#builtin). The pool's key
      # is one of RunnerRole::BUILTIN_NAMES (Pool#validate_builtin!), so
      # the builtin is always found.
      #
      # @param role [Pool::Role::Builtin]
      # @return [Plan::Role]
      sig { params(role: Pool::Role::Builtin).returns(Plan::Role) }
      def resolve_builtin(role)
        builtin = RunnerRole.builtin(name: role.name, labels: role.labels)
        Plan::Role.new(labels: builtin.labels, confined: builtin.confined?)
      end

      # @param fleet [String] the fleet repo
      # @param version [String]
      # @param resolutions [Hash{Dev::RunnerFamily::Id => Resolution}]
      # @return [Plan::Generation] the archive pins by project, one per project
      sig { params(fleet: String, version: String, resolutions: T::Hash[RunnerFamily::Id, Resolution]).returns(Plan::Generation) }
      def generation(fleet, version, resolutions)
        roles = resolutions.values.each_with_object({}) do |resolution, pins|
          address = resolution.role.address
          pins[address.project] = T.must(resolution.pin) if address
        end
        Plan::Generation.new(fleet: fleet, version: version, roles: roles)
      end

      # @param pools_file [PoolsFile]
      # @param host [Host]
      # @param resolutions [Hash{Dev::RunnerFamily::Id => Resolution}]
      # @return [Plan::HostPlan]
      sig { params(pools_file: PoolsFile, host: Host, resolutions: T::Hash[RunnerFamily::Id, Resolution]).returns(Plan::HostPlan) }
      def host_plan(pools_file, host, resolutions)
        families = pools_file.pools_on(host).map do |pool|
          Plan::Family.new(id: pool.id, slots: pool.hosts.fetch(host.name), role: resolutions.fetch(pool.id).role)
        end
        Plan::HostPlan.new(host: host, families: families)
      end

      # @param id [Dev::RunnerFamily::Id] the group's prefix
      # @param pools [Array<Pool>] its pools
      # @param admitted [Array<AdmittedWorkflow>] the group's `workflows:`
      # @return [Plan::Group]
      # @raise [UnpinnedWorkflowProjectError]
      # @raise [WorkflowProjectNoSeriesError]
      # @raise [PublicRepoInUnpinnedGroupError]
      sig { params(id: RunnerFamily::Id, pools: T::Array[Pool], admitted: T::Array[AdmittedWorkflow]).returns(Plan::Group) }
      def group(id, pools, admitted)
        workflows = admitted.map { |workflow| pin(id, workflow) }.uniq.sort
        contract = RunnerGroupContract.new(name: T.must(id.group), workflows: workflows, visibility: T.must(pools.first).visibility)
        repos = pools.flat_map(&:repos).uniq.sort
        refuse_public_repos!(id, pools, repos) unless contract.owned?
        Plan::Group.new(id: id, contract: contract, repos: repos)
      end

      # One admitted workflow's pin: at the series of its project as the
      # fleet pins it.
      #
      # @param id [Dev::RunnerFamily::Id] the group's prefix, to name the line
      # @param workflow [AdmittedWorkflow]
      # @return [String] `<owner/repo>/<path>@refs/tags/v<major>`
      # @raise [UnpinnedWorkflowProjectError]
      # @raise [WorkflowProjectNoSeriesError]
      sig { params(id: RunnerFamily::Id, workflow: AdmittedWorkflow).returns(String) }
      def pin(id, workflow)
        workflow.pin(pinned_project(workflow))
      rescue RoleSource::UnpinnedProjectError => e
        raise UnpinnedWorkflowProjectError,
          "group #{id}: `#{PoolsFile::WORKFLOWS_KEY}: - #{workflow}` names #{workflow.project}, and #{e.message} — a group admits " \
            "workflows of a project the fleet pins in dependencies.rb (`gh \"<owner>/#{workflow.project}\", \"^1\"`), or of " \
            "#{PinnedProject::DEV} (the dev building the plan)"
      rescue PinnedProject::NoSeriesError => e
        raise WorkflowProjectNoSeriesError, "group #{id}: `#{PoolsFile::WORKFLOWS_KEY}: - #{workflow}` — #{e.message}"
      end

      # @param workflow [AdmittedWorkflow]
      # @return [PinnedProject] the running dev for `dev`, else the lock's pin
      # @raise [RoleSource::UnpinnedProjectError]
      sig { params(workflow: AdmittedWorkflow).returns(PinnedProject) }
      def pinned_project(workflow)
        workflow.project == PinnedProject::DEV ? @dev : @roles.pinned(workflow.project)
      end

      # @param id [Dev::RunnerFamily::Id] the group's prefix
      # @param pools [Array<Pool>] its pools, to name the line a repo is on
      # @param repos [Array<String>] the group's selection
      # @return [void]
      # @raise [PublicRepoInUnpinnedGroupError]
      sig { params(id: RunnerFamily::Id, pools: T::Array[Pool], repos: T::Array[String]).void }
      def refuse_public_repos!(id, pools, repos)
        repos.each do |repo|
          next unless @repositories.public?(repo)

          selecting = pools.select { |pool| pool.repos.include?(repo) }.join(", ")
          raise PublicRepoInUnpinnedGroupError,
            "group #{id}: #{repo} is public and the group admits no workflow — an approved fork PR's YAML could land on its " \
              "runners. Give the group a `#{PoolsFile::WORKFLOWS_KEY}:` naming the workflows that may use it, or drop #{repo} " \
              "from `repos:` of pool #{selecting}"
        end
      end
    end
  end
end
