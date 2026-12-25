# typed: strict
# frozen_string_literal: true

require "dev/runner_family/id"
require "dev/slot_registration"
require "dev/ui"
require_relative "diff"
require_relative "enrolled"
require_relative "host_verbs"
require_relative "plan"
require_relative "slot_service"

module Dev
  module Fleet
    # Performs a Diff on this host, one slot at a time (plans#105): a slot
    # is **drained** — GitHub's `busy` read until it is false, for at most
    # the wait — then its service is stopped and the verb acts
    # (HostVerbs: `unregister` for a slot the plan drops, `register --dir
    # <the same dir>` for one it keeps, so the slot's `_work` stays warm);
    # a slot the plan adds or a family nothing holds is enrolled without
    # a wait, since nothing runs there yet. Then the groups: each repo
    # the plan adds is granted, each it drops revoked. Last, every slot
    # of a family the plan declares has its record stamped with the
    # fleet and the generation (SlotRegistration#held_by) — the one write
    # an apply of a plan the host already matches makes.
    #
    # A slot still busy when its wait runs out is left as it is and
    # named; the rest of the diff is applied, and the apply ends raising
    # SlotsBusyError so the exit is non-zero (no `--force`: a job is never
    # cancelled from here; re-run when it is done). A verb that fails on a
    # kept slot has its service started again before the failure is
    # raised, so the slot serves as it did.
    class Applier
      extend T::Sig

      # A slot (or more) was still busy at the end of its wait: everything
      # else was applied; the message names each.
      class SlotsBusyError < RuntimeError; end

      # The plan does not declare this host: the fleet does not know it,
      # so there is nothing to apply — and nothing to empty.
      class UndeclaredHostError < RuntimeError; end

      # How long a slot is given to finish its job, and how often it is asked.
      DEFAULT_WAIT = 600
      POLL_INTERVAL = 15

      # Sleeps for a number of seconds; injected so tests do not.
      Sleeper = T.type_alias { T.proc.params(seconds: Integer).void }

      # @param verbs [HostVerbs] plans#95's verbs, as the composition root binds them
      # @param service [SlotService] stops a kept slot's service before its verb
      # @param registry [#busy?] the GitHub boundary the drain reads; T.untyped so tests fake it
      # @param enrolled [Enrolled::Reader] re-reads the host for the records to stamp
      # @param writer [Dev::SlotRegistration::Writer] writes the stamped records
      # @param wait [Integer] seconds a busy slot is waited for
      # @param sleeper [Proc] how the wait passes
      sig do
        params(
          verbs: HostVerbs, service: SlotService, registry: T.untyped, enrolled: Enrolled::Reader, writer: SlotRegistration::Writer,
          wait: Integer, sleeper: Sleeper,
        ).void
      end
      def initialize(verbs:, service:, registry:, enrolled:, writer:, wait: DEFAULT_WAIT, sleeper: ->(seconds) { sleep(seconds) })
        @verbs = verbs
        @service = service
        @registry = registry
        @enrolled = enrolled
        @writer = writer
        @wait = wait
        @sleeper = sleeper
      end

      # @param plan [Plan]
      # @param diff [Diff] the plan against this host, as Diff.between read it
      # @param ui [Ui] a frame per transition, a note per slot
      # @return [void]
      # @raise [UndeclaredHostError]
      # @raise [SlotsBusyError] after everything else is applied
      sig { params(plan: Plan, diff: Diff, ui: Ui).void }
      def apply!(plan:, diff:, ui:)
        unless diff.host_declared?
          raise UndeclaredHostError,
            "#{diff.host} is not in #{diff.generation}'s plan — the fleet declares #{hosts_clause(plan)}; add the host to the pools " \
              "file's `hosts:` block, or run this on a host it declares"
        end

        busy = T.let([], T::Array[Diff::Slot])
        diff.retires.each { |retire| retire!(retire, busy, ui) }
        diff.amends.each { |amend| amend!(plan, amend, busy, ui) }
        diff.enrolls.each { |enroll| enroll!(plan, enroll, ui) }
        diff.groups.each { |change| converge_group!(change, ui) }
        stamp!(plan, diff, busy, ui)
        return if busy.empty?

        several = busy.length != 1
        raise SlotsBusyError,
          "#{busy.length} slot#{several ? "s" : ""} still busy after #{@wait}s, left as #{several ? "they were" : "it was"}: " \
            "#{busy.map { |slot| slot.id.to_s }.join(", ")} — the rest of the plan is applied; re-run `dev runner apply` when the " \
            "#{several ? "jobs finish" : "job finishes"}"
      end

      private

      # @param retire [Diff::Retire]
      # @param busy [Array<Diff::Slot>] collects the slots left busy
      # @param ui [Ui]
      sig { params(retire: Diff::Retire, busy: T::Array[Diff::Slot], ui: Ui).void }
      def retire!(retire, busy, ui)
        ui.frame("retire #{retire.id}") do
          retire.slots.each { |slot| unregister_drained!(slot, busy, ui) }
        end
      end

      # @param plan [Plan]
      # @param amend [Diff::Amend]
      # @param busy [Array<Diff::Slot>]
      # @param ui [Ui]
      sig { params(plan: Plan, amend: Diff::Amend, busy: T::Array[Diff::Slot], ui: Ui).void }
      def amend!(plan, amend, busy, ui)
        ui.frame("amend #{amend.id} in place") do
          amend.dropped.each { |slot| unregister_drained!(slot, busy, ui) }
          if amend.re_enrolls?
            amend.kept.each { |slot| reenroll_drained!(plan, amend.family, slot, busy, ui) }
          else
            ui.note("{{v}} #{amend.kept.length} slot#{"s" if amend.kept.length != 1} kept as enrolled; #{amend.stamp || "nothing moved"}")
          end
          amend.added.each do |slot|
            @verbs.register_slot(plan: plan, family: amend.family, slot: slot)
            ui.note("{{v}} slot #{slot.number} (#{slot.name}) enrolled in #{slot.dir}")
          end
        end
      end

      # @param plan [Plan]
      # @param enroll [Diff::Enroll]
      # @param ui [Ui]
      sig { params(plan: Plan, enroll: Diff::Enroll, ui: Ui).void }
      def enroll!(plan, enroll, ui)
        ui.frame("enroll #{enroll.id}") do
          @verbs.register_family(plan: plan, family: enroll.family)
          ui.note("{{v}} #{enroll.family.slots} slot#{"s" if enroll.family.slots != 1} enrolled")
        end
      end

      # @param change [Diff::GroupChange]
      # @param ui [Ui]
      sig { params(change: Diff::GroupChange, ui: Ui).void }
      def converge_group!(change, ui)
        return if change.add.empty? && change.remove.empty?

        ui.frame("group #{change.id}") do
          change.add.each { |repo| @verbs.grant(repo: repo, group: change.id, revoke: false) }
          change.remove.each { |repo| @verbs.grant(repo: repo, group: change.id, revoke: true) }
        end
      end

      # Drain, then unregister; a slot still busy is named and left.
      #
      # @param slot [Diff::Slot]
      # @param busy [Array<Diff::Slot>]
      # @param ui [Ui]
      sig { params(slot: Diff::Slot, busy: T::Array[Diff::Slot], ui: Ui).void }
      def unregister_drained!(slot, busy, ui)
        return left_busy(slot, busy, ui) unless drained?(slot, ui)

        @verbs.unregister(slot: slot)
        ui.note("{{v}} slot #{slot.number} (#{slot.name}) unregistered")
      end

      # Drain, stop the service, re-enroll in the same dir; a verb that
      # fails has the service started again before the failure is raised.
      #
      # @param plan [Plan]
      # @param family [Plan::Family]
      # @param slot [Diff::Slot]
      # @param busy [Array<Diff::Slot>]
      # @param ui [Ui]
      sig { params(plan: Plan, family: Plan::Family, slot: Diff::Slot, busy: T::Array[Diff::Slot], ui: Ui).void }
      def reenroll_drained!(plan, family, slot, busy, ui)
        return left_busy(slot, busy, ui) unless drained?(slot, ui)

        @service.stop(slot.dir)
        begin
          @verbs.register_slot(plan: plan, family: family, slot: slot)
        rescue StandardError
          @service.start(slot.dir)
          raise
        end
        ui.note("{{v}} slot #{slot.number} (#{slot.name}) re-enrolled in place, _work kept")
      end

      # Whether the slot is idle, asked of GitHub until it is or the wait
      # runs out.
      #
      # @param slot [Diff::Slot]
      # @param ui [Ui] the wait is a spin
      # @return [Boolean]
      sig { params(slot: Diff::Slot, ui: Ui).returns(T::Boolean) }
      def drained?(slot, ui)
        return true unless slot.enrolled

        scope = slot.id.scope
        return true unless @registry.busy?(scope: scope, name: slot.name)

        ui.spin("slot #{slot.number} (#{slot.name}) is running a job — waiting up to #{@wait}s for it to finish") do
          waited = 0
          idle = T.let(false, T::Boolean)
          until idle || waited >= @wait
            @sleeper.call(POLL_INTERVAL)
            waited += POLL_INTERVAL
            idle = !@registry.busy?(scope: scope, name: slot.name)
          end
          idle
        end
      end

      # @param slot [Diff::Slot]
      # @param busy [Array<Diff::Slot>]
      # @param ui [Ui]
      sig { params(slot: Diff::Slot, busy: T::Array[Diff::Slot], ui: Ui).void }
      def left_busy(slot, busy, ui)
        busy << slot
        ui.note("{{x}} slot #{slot.number} (#{slot.name}) still busy after #{@wait}s — left as it is")
      end

      # Every slot of a family the plan declares, as enrolled now, has its
      # record stamped with the fleet and the generation — but a slot
      # left busy, which was not applied, keeps the record it had. A slot
      # with no record (one from before the record was kept, not
      # re-enrolled by this apply) has nothing to stamp.
      #
      # @param plan [Plan]
      # @param diff [Diff]
      # @param busy [Array<Diff::Slot>]
      # @param ui [Ui]
      sig { params(plan: Plan, diff: Diff, busy: T::Array[Diff::Slot], ui: Ui).void }
      def stamp!(plan, diff, busy, ui)
        declared = T.must(plan.hosts.find { |candidate| candidate.host.name == diff.host }).families.map(&:id)
        skipped = busy.map(&:id)
        stamped = @enrolled.read.families.select { |family| declared.include?(family.id) }.sum do |family|
          family.slots.count do |slot|
            registration = slot.registration
            next false if registration.nil? || skipped.include?(slot.id)
            next false if registration.fleet == plan.generation.fleet && registration.generation == plan.generation.version

            @writer.write!(registration.held_by(fleet: plan.generation.fleet, generation: plan.generation.version), runner_dir: slot.dir)
            true
          end
        end
        ui.note("{{v}} #{stamped} record#{"s" if stamped != 1} now held by #{plan.generation}") if stamped.positive?
      end

      # @param plan [Plan]
      # @return [String] the hosts the plan declares, for the refusal
      sig { params(plan: Plan).returns(String) }
      def hosts_clause(plan)
        names = plan.hosts.map { |host| host.host.name }
        names.empty? ? "no host" : "hosts: #{names.join(", ")}"
      end
    end
  end
end
