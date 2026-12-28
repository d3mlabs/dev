# typed: strict
# frozen_string_literal: true

require "dev/fleet/plan"
require "dev/runner_group_contract"
require "dev/runner_role"
require_relative "execution_context"
require_relative "role_address_loader"
require_relative "role_resolver"

module Dev
  module Cli
    # RoleResolver as `dev runner apply` hands it to `register` for one
    # of a plan's families (plans#105): `--role` in the pinned form —
    # `<project>:<name>@<version>`, the family's own address — resolves
    # from the plan rather than being refused. The plan already holds
    # everything a read of the roles archive would give: the role's
    # labels and confinement (Plan::Role), the group it sits in and that
    # group's pins and visibility (Plan::Group), and the pin — repo and
    # version — the role binds to (Plan::Generation#roles). Every other
    # spelling resolves as the base does. The record written for the
    # slot keeps the pinned address at its version, so `dev runner
    # status` holds the slot against the fleet's record
    # (RecordedRoleLoader's pinned branch).
    #
    # One resolver per family: two families of one role in two groups
    # share an address and differ in placement, so the family is fixed
    # ambient context, not a per-call input.
    class PlanRoleResolver < RoleResolver
      extend T::Sig

      # `--role` spells a pinned address that is not this family's role.
      class NotTheFamilysRoleError < ArgumentError; end

      # The plan lacks what the family's role binds to — the pin of the
      # address's project, the group the family sits in — which a plan
      # the builder rendered always carries; a dev wiring bug.
      class IncompletePlanError < RuntimeError; end

      # @param plan [Dev::Fleet::Plan]
      # @param family [Dev::Fleet::Plan::Family] the family the role is read for
      # @param loader [RoleAddressLoader] the base's read of a repo-form address
      # @param lock_reader [Proc] the base's read of a checkout's lock
      sig { params(plan: Fleet::Plan, family: Fleet::Plan::Family, loader: RoleAddressLoader, lock_reader: LockReader).void }
      def initialize(plan:, family:, loader: RoleAddressLoader.new, lock_reader: ->(root) { Deps::LockfileStore.new(dir: root).read.pins })
        super(loader: loader, lock_reader: lock_reader)
        @plan = plan
        @family = family
      end

      # @param text [String] the `--role` value
      # @param project [ProjectContext, nil]
      # @param checkout_repo [Proc]
      # @return [Resolution]
      # @raise [NotTheFamilysRoleError] a pinned address other than the family's
      # @raise [IncompletePlanError]
      # @raise the base's refusals for any other spelling
      sig { override.params(text: String, project: T.nilable(ProjectContext), checkout_repo: CheckoutRepo).returns(Resolution) }
      def resolve(text, project:, checkout_repo:)
        pinned = pinned_address(text)
        pinned ? from_plan(pinned) : super
      end

      # @param text [String] the `--role` value
      # @param project [ProjectContext, nil]
      # @param checkout_repo [Proc]
      # @return [Resolution]
      # @raise [NotTheFamilysRoleError] a pinned address other than the family's
      # @raise [IncompletePlanError]
      # @raise the base's refusals for any other spelling
      sig { override.params(text: String, project: T.nilable(ProjectContext), checkout_repo: CheckoutRepo).returns(Resolution) }
      def declaring(text, project:, checkout_repo:)
        pinned = pinned_address(text)
        pinned ? from_plan(pinned) : super
      end

      private

      # @param text [String]
      # @return [Dev::RunnerRole::Address::Pinned, nil] the pinned address `text` spells; nil for any other spelling
      # @raise [Dev::RunnerRole::Address::MalformedAddressError]
      sig { params(text: String).returns(T.nilable(RunnerRole::Address::Pinned)) }
      def pinned_address(text)
        return nil unless RunnerRole::Address.spelled?(text)

        address = RunnerRole::Address.parse(text)
        address.is_a?(RunnerRole::Address::Pinned) ? address : nil
      end

      # The family's role as the plan declares it, bound to the pin's
      # repo at the pin's version and placed in the family's group.
      #
      # @param address [Dev::RunnerRole::Address::Pinned] as typed
      # @return [Resolution]
      # @raise [NotTheFamilysRoleError]
      # @raise [IncompletePlanError]
      sig { params(address: RunnerRole::Address::Pinned).returns(Resolution) }
      def from_plan(address)
        declared = @family.role.address
        unless declared && declared.without_ref == address.without_ref
          raise NotTheFamilysRoleError,
            "--role #{address} is not #{@family.id}'s role — the plan reads " \
              "#{declared || "dev's builtin #{@family.builtin} (labels #{@family.role.labels.join(",")})"} there"
        end

        pin = @plan.generation.roles.fetch(address.project) do
          raise IncompletePlanError, "#{@plan.generation}'s plan pins no roles archive for #{address.project}, yet #{@family.id} reads its role from one"
        end
        ref = address.ref
        if ref && ref != pin.version
          raise NotTheFamilysRoleError,
            "--role #{address} names a version #{@plan.generation}'s plan does not pin — #{@family.id} reads #{address.without_ref} at #{pin.version}"
        end
        role = RunnerRole.declared(
          name: address.name, labels: @family.role.labels, group: group_contract,
          confinement: @family.role.confined ? RunnerRole::Confinement::CONFINED : RunnerRole::Confinement::NONE,
          address: RunnerRole::Address::AtRepo.new(repo: pin.repo, name: address.name), version: pin.version,
        )
        Resolution.new(role: role, address: declared, ref: pin.version, version: pin.version)
      end

      # The group the family's slots join, with the plan's pins and
      # visibility for it; nil for a repo-scoped family, which joins none.
      #
      # @return [Dev::RunnerGroupContract, nil]
      # @raise [IncompletePlanError] an org family whose group the plan does not list
      sig { returns(T.nilable(RunnerGroupContract)) }
      def group_contract
        return nil unless @family.id.org_scoped?

        prefix = T.must(@family.id.group_prefix)
        group = @plan.groups.find { |candidate| candidate.id == prefix }
        raise IncompletePlanError, "#{@plan.generation}'s plan lists no group #{prefix}, yet #{@family.id} sits in it" unless group

        group.contract
      end
    end
  end
end
