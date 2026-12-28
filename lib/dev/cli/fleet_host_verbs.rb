# typed: strict
# frozen_string_literal: true

require "dev/fleet/diff"
require "dev/fleet/host_verbs"
require "dev/fleet/plan"
require "dev/runner_family/id"
require "dev/runner_role"
require_relative "builtins/runner_grant_command"
require_relative "builtins/runner_register_command"
require_relative "builtins/runner_unregister_command"
require_relative "execution_context"
require_relative "flag_vocabulary"
require_relative "plan_role_resolver"
require_relative "role_resolver"

module Dev
  module Cli
    # Dev::Fleet::HostVerbs bound to plans#95's builtins: each transition
    # `dev runner apply` performs is one `register`, `unregister` or
    # `grant` run, spelled as an operator would type it and parsed
    # through the verb's own flag vocabulary — so an apply does what the
    # by-hand command does, refusals included. A family the plan
    # declares enrolls whole (`register --role <address> --slots <n>`);
    # a kept or added slot enrolls in its own dir under its own name
    # (`--dir <dir> --name <name>`: an existing dir is re-enrolled in
    # place, its `_work` kept); a slot the plan drops is `unregister
    # <slot id> --yes`; a group's selection moves by `grant <repo>
    # <org>:<group> [--revoke]`. `register` reads the family's role from
    # the plan (PlanRoleResolver) — the pinned address is the plan's to
    # answer, and the record written for the slot keeps it.
    #
    # A repo-scoped family is the repo's own lane (`--repo <owner/repo>`);
    # an org family's pinned role is its project's org's; a builtin role
    # at an org is a human's pool (`--org --labels … --group <group>`;
    # `--role agent` before the labels for the agent), whose repo
    # `register` derives from the enclosing checkout as it does by hand.
    class FleetHostVerbs < Dev::Fleet::HostVerbs
      extend T::Sig

      # Builds the register verb over the resolver a family's role is read
      # through; the composition root binds the rest of its seams.
      RegisterFactory = T.type_alias { T.proc.params(role_resolver: RoleResolver).returns(Builtins::RunnerRegisterCommand) }

      # @param context [ExecutionContext] the apply's own: the Ui each verb speaks on, the project (if any) register derives a repo from
      # @param register_factory [RegisterFactory]
      # @param unregister [Builtins::RunnerUnregisterCommand]
      # @param grant [Builtins::RunnerGrantCommand]
      # @param vocabulary [FlagVocabulary] parses each verb's words as the service would
      sig do
        params(
          context: ExecutionContext, register_factory: RegisterFactory, unregister: Builtins::RunnerUnregisterCommand,
          grant: Builtins::RunnerGrantCommand, vocabulary: FlagVocabulary,
        ).void
      end
      def initialize(context:, register_factory:, unregister:, grant:, vocabulary: FlagVocabulary.new)
        super()
        @context = context
        @register_factory = register_factory
        @unregister = unregister
        @grant = grant
        @vocabulary = vocabulary
      end

      sig { override.params(plan: Dev::Fleet::Plan, family: Dev::Fleet::Plan::Family).void }
      def register_family(plan:, family:)
        register(plan, family, [Builtins::RunnerRegisterCommand::SLOTS_FLAG, family.slots.to_s])
      end

      sig { override.params(plan: Dev::Fleet::Plan, family: Dev::Fleet::Plan::Family, slot: Dev::Fleet::Diff::Slot).void }
      def register_slot(plan:, family:, slot:)
        register(plan, family, [Builtins::RunnerRegisterCommand::DIR_FLAG, slot.dir, Builtins::RunnerRegisterCommand::NAME_FLAG, slot.name])
      end

      sig { override.params(slot: Dev::Fleet::Diff::Slot).void }
      def unregister(slot:)
        run(@unregister, ["unregister"], [slot.id.to_s, Builtins::RunnerUnregisterCommand::YES_FLAG])
      end

      sig { override.params(repo: String, group: RunnerFamily::Id, revoke: T::Boolean).void }
      def grant(repo:, group:, revoke:)
        words = [repo, group.to_s]
        words << Builtins::RunnerGrantCommand::REVOKE_FLAG if revoke
        run(@grant, ["grant"], words)
      end

      private

      # @param plan [Dev::Fleet::Plan]
      # @param family [Dev::Fleet::Plan::Family]
      # @param placement [Array<String>] the words placing the slots: `--slots <n>`, or `--dir … --name …`
      sig { params(plan: Dev::Fleet::Plan, family: Dev::Fleet::Plan::Family, placement: T::Array[String]).void }
      def register(plan, family, placement)
        command = @register_factory.call(PlanRoleResolver.new(plan: plan, family: family))
        run(command, ["register"], role_words(family) + placement + [Builtins::RunnerRegisterCommand::YES_FLAG])
      end

      # The words naming what a family's slots are for and where: a pinned
      # role by its address; a builtin by its labels, named first unless
      # it is the build host, which bare `--labels` enrolls; a repo-scoped
      # family as the repo's lane, a builtin at an org as a human's pool
      # in the family's group.
      #
      # @param family [Dev::Fleet::Plan::Family]
      # @return [Array<String>]
      sig { params(family: Dev::Fleet::Plan::Family).returns(T::Array[String]) }
      def role_words(family)
        address = family.role.address
        builtin = family.builtin
        words = if address
          [Builtins::RunnerRegisterCommand::ROLE_FLAG, address.without_ref.to_s]
        else
          named = builtin == RunnerRole::BUILD_HOST_NAME ? [] : [Builtins::RunnerRegisterCommand::ROLE_FLAG, T.must(builtin)]
          named + [Builtins::RunnerRegisterCommand::LABELS_FLAG, family.role.labels.join(",")]
        end
        id = family.id
        return words + [Builtins::RunnerRegisterCommand::REPO_FLAG, id.scope] unless id.org_scoped?
        return words if address

        words + [Builtins::RunnerRegisterCommand::ORG_FLAG, Builtins::RunnerRegisterCommand::GROUP_FLAG, T.must(id.group)]
      end

      # @param command [Command] the verb
      # @param path [Array<String>] the verb's path under `runner`, for a usage error's wording
      # @param words [Array<String>] its argv
      sig { params(command: BuiltinCommand, path: T::Array[String], words: T::Array[String]).void }
      def run(command, path, words)
        command.call(args: @vocabulary.parse(command, path: ["runner", *path], args: words), context: @context)
      end
    end
  end
end
