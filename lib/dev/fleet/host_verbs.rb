# typed: strict
# frozen_string_literal: true

require "dev/runner_family/id"
require_relative "diff"
require_relative "plan"

module Dev
  module Fleet
    # What `dev runner apply` acts through on a host: plans#95's verbs,
    # one method each, so the apply composes them and never re-implements
    # an enrollment. The composition root binds them to the runner
    # commands (`register`, `unregister`, `grant`); tests bind fakes that
    # record the calls.
    #
    # `register` is spelled two ways, as the verb is: a family whole —
    # `--slots N`, the verb naming and placing the slots — for one
    # nothing holds, and one slot in its own dir — `--dir <dir> --name
    # <name>` — for a slot kept warm or added beside its siblings.
    class HostVerbs
      extend T::Sig
      extend T::Helpers
      abstract!

      # Enroll a plan's family whole: `dev runner register … --slots N`.
      #
      # @param plan [Plan] the plan the family is read from (its groups, its pins)
      # @param family [Plan::Family]
      # @return [void]
      sig { abstract.params(plan: Plan, family: Plan::Family).void }
      def register_family(plan:, family:); end

      # Enroll or re-enroll one slot of a plan's family in a dir of its
      # own: `dev runner register … --dir <dir> --name <name>`. A dir that
      # holds the slot is re-enrolled in place, its `_work` kept.
      #
      # @param plan [Plan]
      # @param family [Plan::Family]
      # @param slot [Diff::Slot] the slot's name and dir
      # @return [void]
      sig { abstract.params(plan: Plan, family: Plan::Family, slot: Diff::Slot).void }
      def register_slot(plan:, family:, slot:); end

      # Remove one slot: `dev runner unregister <slot id> --yes`.
      #
      # @param slot [Diff::Slot]
      # @return [void]
      sig { abstract.params(slot: Diff::Slot).void }
      def unregister(slot:); end

      # Grant or revoke a repo's access to a group: `dev runner grant
      # <repo> <org>:<group> [--revoke]`.
      #
      # @param repo [String] "owner/repo"
      # @param group [Dev::RunnerFamily::Id] the group's prefix id
      # @param revoke [Boolean]
      # @return [void]
      sig { abstract.params(repo: String, group: RunnerFamily::Id, revoke: T::Boolean).void }
      def grant(repo:, group:, revoke:); end
    end
  end
end
