# typed: strict
# frozen_string_literal: true

require "dev/runner_groups"
require "dev/ui"
require_relative "diff"
require_relative "enrolled"
require_relative "plan"

module Dev
  module Fleet
    # The GitHub half of a fleet's deploy (dev#1084): the runner groups
    # the plan declares, converged at the org by the deployer — the one
    # party that writes a group — before any host's dispatch. In plan
    # order, per group: the group created or re-converged to its
    # contract (visibility, the workflow pins from the pools file's
    # `workflows:`), then, for a selected group, its selection written
    # from the plan's `repos:` — each repo admitted through the same
    # RunnerGroups#admit! `dev runner register` uses, so every refusal
    # register would make (a public repo into an unpinned group) is made
    # here first, and each repo selected that the plan no longer names
    # excluded. An open group has no selection to write.
    #
    # The preview is the same reading a host's frame makes of a group
    # (Diff.group_state): what GitHub records against the plan, nothing
    # written.
    class GroupDeployer
      extend T::Sig

      # @param groups [Dev::RunnerGroups] the group writes, `register`'s own
      # @param reader [Enrolled::GroupReader] a group as GitHub has it
      sig { params(groups: RunnerGroups, reader: Enrolled::GroupReader).void }
      def initialize(groups:, reader:)
        @groups = groups
        @reader = reader
      end

      # How each of the plan's groups stands at GitHub, in plan order.
      #
      # @param plan [Plan]
      # @return [Array<Diff::GroupState>]
      # @raise [Dev::RunnerRegistry::QueryError] a group could not be read
      sig { params(plan: Plan).returns(T::Array[Diff::GroupState]) }
      def preview(plan)
        plan.groups.map { |group| Diff.group_state(group, @reader.read(group.id), fleet: plan.generation.fleet) }
      end

      # Converge every group the plan declares, in plan order.
      #
      # @param plan [Plan]
      # @param ui [Ui] one frame per group
      # @return [void]
      # @raise [Dev::RunnerGroups::NoSuchGroupError] a named group the org lacks
      # @raise [Dev::RunnerGroups::UnpinnedGroupError] a public repo into an unpinned group
      # @raise [Dev::RunnerRegistry::QueryError, Dev::RunnerRegistry::AmendError] GitHub refused a read or a write
      sig { params(plan: Plan, ui: Ui).void }
      def converge!(plan, ui:)
        plan.groups.each do |group|
          org = group.id.org
          ui.frame("group #{group.id}") do
            recorded = @groups.converge!(group.contract, org:, ui:)
            next unless recorded.selected?

            group.repos.each { |repo| @groups.admit!(recorded, repo, org:, ui:) }
            selected = @reader.read(group.id)&.repos || []
            selected.reject { |repo| group.repos.any? { |declared| declared.casecmp?(repo) } }.each do |repo|
              @groups.exclude!(recorded, repo, org:, ui:)
            end
          end
        end
      end
    end
  end
end
