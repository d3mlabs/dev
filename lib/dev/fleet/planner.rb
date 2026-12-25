# typed: strict
# frozen_string_literal: true

require "dev/runner_family/id"
require "dev/runner_group_contract"
require "dev/runner_role"
require_relative "plan"
require_relative "pool"
require_relative "pools_file"
require_relative "repository_visibility"
require_relative "role_source"

module Dev
  module Fleet
    # Derives a fleet's Plan from its PoolsFile: each pool's role resolved
    # — a pinned one read from the lock's roles archive (RoleSource) and
    # placed where the pool puts it (RunnerRole::Declaration#place), an
    # inline one the build host it spells — then laid out per host (the
    # families each carries, with slots) and per runner group (the
    # selection, and the workflow pins of every role in it). The
    # generation is the fleet's version with each roles archive's pin.
    #
    # What the join refuses, the pools file alone could not: a `role:`
    # the pin's archive lacks, a role pinning no workflow placed in a
    # group (a declared role's group is pinned — RunnerRole.declared), and
    # a public repo selected into a group no role pins to a workflow, the
    # rule `dev runner register` holds at admit (RunnerGroups#admit!),
    # held here at build so a fleet never ships a plan a host would
    # refuse. The visibility port is asked only for that: a private repo
    # in such a group is the owner's call.
    #
    # The role source and the visibility port are fixed for a checkout
    # and so are constructor-owned; the pools file and version are per
    # call.
    class Planner
      extend T::Sig

      # A pool's pinned role could not be read: unpinned project, archive
      # not installed, role not published, not one declaration.
      class RoleUnreadableError < RuntimeError; end

      # A pool's pinned role cannot be placed where the pool puts it: it
      # pins no workflow and the pool is in a runner group, or it pins
      # workflows and its project keeps no semver version.
      class RolePlacementError < RuntimeError; end

      # A public repo is selected into a group no role pins to a workflow.
      class PublicRepoInUnpinnedGroupError < RuntimeError; end

      # One pool's role, resolved: the runner role as dev's verbs know it,
      # and — for a pinned role — the archive pin it was read from.
      class Resolution < T::Struct
        const :role, RunnerRole
        const :address, T.nilable(RunnerRole::Address::Pinned), default: nil
        const :pin, T.nilable(Plan::RolePin), default: nil
      end

      # @param roles [RoleSource] where a `role:` is read from
      # @param repositories [RepositoryVisibility] who says whether a repo is public
      sig { params(roles: RoleSource, repositories: RepositoryVisibility).void }
      def initialize(roles:, repositories:)
        @roles = roles
        @repositories = repositories
      end

      # @param pools_file [PoolsFile]
      # @param fleet [String] the fleet repo, "owner/repo"
      # @param version [String] the fleet's VERSION: the generation
      # @return [Plan]
      # @raise [RoleUnreadableError]
      # @raise [RolePlacementError]
      # @raise [PublicRepoInUnpinnedGroupError]
      sig { params(pools_file: PoolsFile, fleet: String, version: String).returns(Plan) }
      def plan(pools_file, fleet:, version:)
        resolutions = pools_file.pools.to_h { |pool| [pool.id, resolve(pool)] }
        Plan.new(
          generation: generation(fleet, version, resolutions),
          hosts: pools_file.hosts.values.map { |host| host_plan(pools_file, host, resolutions) },
          groups: pools_file.groups.map { |id, pools| group(id, pools, resolutions) },
        )
      end

      private

      # @param pool [Pool]
      # @return [Resolution]
      # @raise [RoleUnreadableError]
      # @raise [RolePlacementError]
      sig { params(pool: Pool).returns(Resolution) }
      def resolve(pool)
        role = pool.role
        case role
        when Pool::Role::Pinned then resolve_pinned(pool, role.address)
        when Pool::Role::Inline then Resolution.new(role: RunnerRole.build_host(labels: role.labels, group: inline_group(pool)))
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
      # @raise [RolePlacementError]
      sig { params(pool: Pool, address: RunnerRole::Address::Pinned).returns(Resolution) }
      def resolve_pinned(pool, address)
        read = @roles.read(address)
        role = read.declaration.place(group: pool.id.group, visibility: pool.visibility, repo: read.repo, version: read.version)
        Resolution.new(role: role, address: address.at(read.ref), pin: Plan::RolePin.new(repo: read.repo, version: read.ref))
      rescue RoleSource::RoleError => e
        raise RoleUnreadableError, "pool #{pool}: `#{pool.role}` — #{e.message}"
      rescue RunnerRole::DeclarationError => e
        raise RolePlacementError, "pool #{pool}: `#{pool.role}` — #{e.message}"
      end

      # The group an inline pool's build host joins: a human's, pinned to
      # nothing, at the pool's visibility; none at a repo.
      #
      # @param pool [Pool]
      # @return [Dev::RunnerGroupContract, nil]
      sig { params(pool: Pool).returns(T.nilable(RunnerGroupContract)) }
      def inline_group(pool)
        group = pool.id.group
        group && RunnerGroupContract.new(name: group, visibility: pool.visibility)
      end

      # @param fleet [String] the fleet repo
      # @param version [String]
      # @param resolutions [Hash{Dev::RunnerFamily::Id => Resolution}]
      # @return [Plan::Generation] the archive pins by project, one per project
      sig { params(fleet: String, version: String, resolutions: T::Hash[RunnerFamily::Id, Resolution]).returns(Plan::Generation) }
      def generation(fleet, version, resolutions)
        roles = resolutions.values.each_with_object({}) do |resolution, pins|
          address = resolution.address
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
          resolution = resolutions.fetch(pool.id)
          role = Plan::Role.new(labels: resolution.role.labels, confined: resolution.role.confined?, address: resolution.address)
          Plan::Family.new(id: pool.id, slots: pool.hosts.fetch(host.name), role: role)
        end
        Plan::HostPlan.new(host: host, families: families)
      end

      # @param id [Dev::RunnerFamily::Id] the group's prefix
      # @param pools [Array<Pool>] its pools
      # @param resolutions [Hash{Dev::RunnerFamily::Id => Resolution}]
      # @return [Plan::Group]
      # @raise [PublicRepoInUnpinnedGroupError]
      sig { params(id: RunnerFamily::Id, pools: T::Array[Pool], resolutions: T::Hash[RunnerFamily::Id, Resolution]).returns(Plan::Group) }
      def group(id, pools, resolutions)
        workflows = pools.flat_map { |pool| resolutions.fetch(pool.id).role.group&.workflows || [] }.uniq.sort
        contract = RunnerGroupContract.new(name: T.must(id.group), workflows: workflows, visibility: T.must(pools.first).visibility)
        repos = pools.flat_map(&:repos).uniq.sort
        refuse_public_repos!(id, pools, repos) unless contract.owned?
        Plan::Group.new(id: id, contract: contract, repos: repos)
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
            "group #{id}: #{repo} is public and no role in the group pins a workflow — an approved fork PR's YAML could land on " \
              "its runners. Give the group a `role:` that declares `workflows:`, or drop #{repo} from `repos:` of pool #{selecting}"
        end
      end
    end
  end
end
