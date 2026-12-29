# typed: strict
# frozen_string_literal: true

require "etc"
require "pathname"
require "socket"
require "dev/fleet/diff"
require "dev/fleet/enrolled"
require "dev/fleet/host_record"
require "dev/fleet/plan"
require "dev/fleet/plan_archive"
require "dev/runner_discovery"
require "dev/runner_host"
require "dev/runner_registry"
require "dev/runner_user"
require "dev/ui"

module Dev
  module Cli
    # What `dev runner plan` and `dev runner apply` both read first: the
    # plan the argument names (Dev::Fleet::PlanArchive), this host's
    # enrollments under the operator's home and the host rule's runner
    # user's (Dev::Fleet::Enrolled::Reader over discovery and GitHub's
    # records), GitHub's record of each runner group the plan puts this
    # host's families in, and the diff between them (Dev::Fleet::Diff).
    # The host is named as the fleet named it at `dev runner join` — the
    # host record's name (Dev::Fleet::HostRecord), the key the pools
    # file's `hosts:` block spells — and by its hostname on a host that
    # never joined the plan's fleet.
    class FleetHostReader
      extend T::Sig

      # The plan and the diff, with the reader `apply` re-reads the host
      # through afterwards and the runner user it writes as.
      class Reading < T::Struct
        const :plan, Dev::Fleet::Plan
        const :diff, Dev::Fleet::Diff
        const :enrolled, Dev::Fleet::Enrolled::Reader
        const :runner_user, T.nilable(Dev::RunnerUser)
      end

      # Answers this host's name; injected so tests name one.
      Hostname = T.type_alias { T.proc.returns(String) }

      # @param plan_archive [Dev::Fleet::PlanArchive] reads the plan from what the argument names
      # @param discovery [Dev::RunnerDiscovery] this host's enrollments under the operator's home
      # @param registry [#find, #group, #group_repositories, #busy?] the GitHub boundary; T.untyped so tests fake it
      # @param runner_user_factory [Dev::RunnerHost::RunnerUserFactory] the host rule's user, whose home is scanned too; nil off Linux
      # @param hostname [Hostname] the fallback name, for a host that never joined the plan's fleet
      # @param host_records [Dev::Fleet::HostRecord::Store] the fleets this host joined, naming it
      # @param operator [String] the user the management slot's service must run as
      sig do
        params(
          plan_archive: Dev::Fleet::PlanArchive, discovery: Dev::RunnerDiscovery, registry: T.untyped,
          runner_user_factory: Dev::RunnerHost::RunnerUserFactory, hostname: Hostname, host_records: Dev::Fleet::HostRecord::Store, operator: String,
        ).void
      end
      def initialize(plan_archive: Dev::Fleet::PlanArchive.new, discovery: Dev::RunnerDiscovery.new, registry: Dev::RunnerRegistry.new,
        runner_user_factory: ->(ui) { Dev::RunnerUser.for_host(ui: ui) }, hostname: -> { Socket.gethostname },
        host_records: Dev::Fleet::HostRecord::Store.new, operator: T.must(Etc.getpwuid(Process.uid)).name)
        @plan_archive = plan_archive
        @discovery = discovery
        @registry = registry
        @runner_user_factory = runner_user_factory
        @hostname = hostname
        @host_records = host_records
        @operator = operator
      end

      # @param path [Pathname] the archive, stage or `plan.yml`
      # @param ui [Ui] what the host rule's user resolution speaks on
      # @return [Reading]
      # @raise [Dev::Fleet::PlanArchive::NoPlanError]
      # @raise [Dev::Fleet::Plan::UnknownSchemaError] a plan a newer dev wrote — `dev up` reads the current one
      # @raise [Dev::Fleet::Plan::MalformedPlanError]
      # @raise [Dev::RunnerRegistry::QueryError] GitHub could not be asked
      # @raise [Dev::Fleet::HostRecord::MalformedRecordError] the host's record of the fleet cannot be read
      sig { params(path: Pathname, ui: Ui).returns(Reading) }
      def read(path, ui:)
        plan = @plan_archive.read(path)
        runner_user = @runner_user_factory.call(ui)
        discovery = runner_user ? @discovery.also_under(runner_user.home) : @discovery
        enrolled = Dev::Fleet::Enrolled::Reader.new(discovery: discovery, registry: @registry)
        host = @host_records.host_name(fleet: plan.generation.fleet)&.to_s || @hostname.call
        groups = groups_of(plan, host).to_h { |group| [group.id, enrolled.group(group.id)] }
        diff = Dev::Fleet::Diff.between(plan: plan, host: host, enrolled: enrolled.read, groups: groups, operator: @operator)
        Reading.new(plan: plan, diff: diff, enrolled: enrolled, runner_user: runner_user)
      end

      private

      # The runner groups this host has a say in: those a family the plan
      # puts here sits in. Only these are asked of GitHub — a group of
      # another host's families is that host's to converge.
      #
      # @param plan [Dev::Fleet::Plan]
      # @param host [String]
      # @return [Array<Dev::Fleet::Plan::Group>]
      sig { params(plan: Dev::Fleet::Plan, host: String).returns(T::Array[Dev::Fleet::Plan::Group]) }
      def groups_of(plan, host)
        host_plan = plan.hosts.find { |candidate| candidate.host.name == host }
        return [] unless host_plan

        prefixes = host_plan.families.map(&:id).select(&:org_scoped?).filter_map(&:group_prefix)
        plan.groups.select { |group| prefixes.include?(group.id) }
      end
    end
  end
end
