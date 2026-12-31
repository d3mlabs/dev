# typed: strict
# frozen_string_literal: true

require "dev/runner_family/id"
require "dev/runner_role"
require "dev/runner_slots"
require "dev/value_equality"
require_relative "enrolled"
require_relative "host_name"
require_relative "management"
require_relative "plan"

module Dev
  module Fleet
    # What a host must do to carry its share of a plan (plans#105): the
    # structured difference between the plan's families for this host and
    # the families enrolled here (Enrolled), per family by id — **enroll**
    # one nothing holds, **amend** one in place, **retire** one the plan
    # no longer declares — with the slots by ordinal each touches; and per
    # runner group this host's families sit in, how GitHub records it
    # against the plan (GroupState) — observed only: a group is the
    # deployer's, converged by `dev deploy runners` before a host's
    # dispatch (dev#1084), so a drift here is a fact for the frame, not a
    # transition. `dev runner plan` prints it; `dev runner apply` performs
    # it. Pure: computed from the plan and what was read, nothing asked.
    #
    # A family matching the plan in every respect but its record's fleet
    # and generation is an amend too — the record gains the generation
    # (Amend#re_enrolls? is false: nothing is re-enrolled for it). One
    # matching in every respect is unchanged. A host the plan does not
    # declare has no diff to speak of (#host_declared?): the fleet does
    # not know it, which is a fact to report, not a host to empty.
    #
    # A host carries several owners' fleets (dev#1207), and a plan speaks
    # for its fleet's families alone: those scoped to the fleet's owner,
    # and those its record stamps whatever their scope
    # (Plan::Generation#speaks_for?). Every other family enrolled here is
    # another owner's — neither retired nor amended, named once
    # (#another_owners) so the frame says it was seen and left alone.
    #
    # The fleet's management slot (Plan#management, dev#1208) is
    # observed, never transitioned: it is the hands `apply` runs in, made
    # by `dev runner join` on the host and left to it. Its family is in
    # no enroll, amend or retire — on a declared host or one the plan
    # does not know — and #management says which of three states it is in
    # (ManagementSlot): enrolled as the plan reads it, absent, or behind
    # (a label or the service's user differs).
    class Diff
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The fleet's management slot on this host, as the diff observes it.
      class ManagementSlot < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        # How the slot stands against the plan.
        class State < T::Enum
          enums do
            Enrolled = new("enrolled")
            Absent = new("absent")
            Behind = new("behind")
          end
        end

        const :management, Management
        const :host, String
        const :state, State
        # The slot's runner name; nil when absent.
        const :name, T.nilable(String), default: nil
        # What differs, when behind.
        const :behind, T::Array[String], default: []

        sig { returns(RunnerFamily::Id) }
        def id
          management.slot_id
        end

        # Whether `apply` has its hands: the slot is there, however it stands.
        sig { returns(T::Boolean) }
        def present?
          state != State::Absent
        end

        # @return [String] the line `dev runner plan` prints, glyph aside
        sig { returns(String) }
        def to_s
          current = state
          case current
          when State::Enrolled then "management slot #{id} (#{name}) — this deploy's hands"
          when State::Absent then "no management slot for #{management.fleet} — `#{management.join_command}` on #{host}, then deploy"
          when State::Behind
            "management slot #{id} behind (#{behind.join("; ")}) — `#{management.join_command}` on #{host} by hand; applying the rest"
          else T.absurd(current)
          end
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [management, host, state, name, behind]
        end
      end

      # One slot a transition touches: its id, its runner name, and its
      # dir — the one it is enrolled in, which `register --dir` keeps
      # warm, or the one beside its siblings it will be enrolled in.
      class Slot < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :id, RunnerFamily::Id
        const :name, String
        const :dir, String
        const :enrolled, T::Boolean

        # The slot's ordinal.
        sig { returns(Integer) }
        def number
          T.must(id.slot)
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [id, name, dir, enrolled]
        end
      end

      # A family the plan declares and nothing here holds: `register`
      # enrolls it whole, naming and placing its slots.
      class Enroll < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :family, Plan::Family

        sig { returns(RunnerFamily::Id) }
        def id
          family.id
        end

        # @return [String] the line `dev runner plan` prints
        sig { returns(String) }
        def to_s
          "enroll #{id}: #{family.slots} slot#{"s" if family.slots != 1}, #{Diff.role_clause(family)}"
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [family]
        end
      end

      # A family both hold, differently: each kept slot is re-enrolled in
      # its own dir when the role or the group moved (`changes`), slots
      # the plan adds are enrolled beside them, slots past the plan's
      # count are retired, and every record gains the plan's generation
      # (`stamp` says what the record said before).
      class Amend < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :family, Plan::Family
        const :kept, T::Array[Slot]
        const :added, T::Array[Slot]
        const :dropped, T::Array[Slot]
        const :changes, T::Array[String]
        const :stamp, T.nilable(String)

        sig { returns(RunnerFamily::Id) }
        def id
          family.id
        end

        # Whether the kept slots are re-enrolled: the role, the labels,
        # the confinement or the group's pin moved under them.
        sig { returns(T::Boolean) }
        def re_enrolls?
          !changes.empty?
        end

        # @return [String] the line `dev runner plan` prints
        sig { returns(String) }
        def to_s
          parts = changes.dup
          parts << "slots #{kept.length + dropped.length} → #{kept.length + added.length}" unless added.empty? && dropped.empty?
          record = stamp
          parts << record if record
          "amend #{id} in place: #{parts.join("; ")}"
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [family, kept, added, dropped, changes, stamp]
        end
      end

      # A family enrolled here that the plan does not declare: every slot
      # is unregistered.
      class Retire < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :id, RunnerFamily::Id
        const :slots, T::Array[Slot]

        # @return [String] the line `dev runner plan` prints
        sig { returns(String) }
        def to_s
          "retire #{id}: #{slots.length} slot#{"s" if slots.length != 1} (#{slots.map(&:name).join(", ")})"
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [id, slots]
        end
      end

      # A family enrolled here that is another owner's: scoped to an owner
      # other than the fleet's and held by no record of this fleet. Out of
      # the diff — nothing is enrolled, amended or retired for it — and
      # named once, as whose it is.
      class AnotherOwners < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :id, RunnerFamily::Id

        # The owner whose the family is: its id's org.
        sig { returns(String) }
        def owner
          id.org
        end

        # @return [String] the line `dev runner plan` prints
        sig { returns(String) }
        def to_s
          "#{id} — #{owner}'s, not this fleet's"
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [id]
        end
      end

      # One runner group this host's families sit in, as GitHub records
      # it against the plan: observed, never transitioned from here. The
      # group is the deployer's — `dev deploy runners` at the fleet repo
      # creates it, pins it and writes its selection before any host's
      # dispatch — so a host reads it and says what stands, and a drift
      # names the deployer, the one verb that converges it.
      class GroupState < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :group, Plan::Group
        # @return [String] the fleet whose deploy owns the group, for the remedy
        const :fleet, String
        # @return [Array<String>] what differs from the declaration; empty when as declared
        const :drift, T::Array[String]

        sig { returns(RunnerFamily::Id) }
        def id
          group.id
        end

        # Whether GitHub records the group as the plan declares it.
        sig { returns(T::Boolean) }
        def as_declared?
          drift.empty?
        end

        # @return [String] the line `dev runner plan` prints
        sig { returns(String) }
        def to_s
          return "group #{id} as declared" if as_declared?

          "group #{id}: #{drift.join("; ")} — the deployer's: `dev deploy runners` at #{fleet}"
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [group, fleet, drift]
        end
      end

      sig { returns(String) }
      attr_reader :host

      sig { returns(Plan::Generation) }
      attr_reader :generation

      sig { returns(T::Array[Enroll]) }
      attr_reader :enrolls

      sig { returns(T::Array[Amend]) }
      attr_reader :amends

      sig { returns(T::Array[Retire]) }
      attr_reader :retires

      # The families enrolled as the plan declares them, generation included.
      sig { returns(T::Array[RunnerFamily::Id]) }
      attr_reader :unchanged

      # The families enrolled here that are another owner's: left alone.
      sig { returns(T::Array[AnotherOwners]) }
      attr_reader :another_owners

      # The runner groups this host's org families sit in, as observed.
      sig { returns(T::Array[GroupState]) }
      attr_reader :groups

      class << self
        extend T::Sig

        # The diff between a plan and a host.
        #
        # @param plan [Plan]
        # @param host [String] this host's name, as the plan's `hosts:` spells it
        # @param enrolled [Enrolled] this host's enrollments
        # @param groups [Hash{Dev::RunnerFamily::Id => Enrolled::Group, nil}] GitHub's
        #   record of each runner group the plan puts this host's families in; nil where the org has none
        # @param operator [String, nil] the user the management slot's service must run as; nil
        #   when the reader does not know (the slot's user is then not read)
        # @return [Diff]
        sig do
          params(
            plan: Plan, host: String, enrolled: Enrolled, groups: T::Hash[RunnerFamily::Id, T.nilable(Enrolled::Group)], operator: T.nilable(String),
          ).returns(Diff)
        end
        def between(plan:, host:, enrolled:, groups:, operator: nil)
          host_plan = plan.hosts.find { |candidate| candidate.host.name == host }
          return new(host: host, generation: plan.generation, host_declared: false) unless host_plan

          management = management_slot(plan.management, host_plan.host.host_name, enrolled.family(plan.management.id), operator)
          declared = host_plan.families.to_h { |family| [family.id, family] }
          group_states = plan.groups.filter_map do |group|
            next unless declared.keys.any? { |id| id.org_scoped? && id.group_prefix == group.id }

            group_state(group, groups.fetch(group.id, nil), fleet: plan.generation.fleet)
          end
          enrolls = T.let([], T::Array[Enroll])
          amends = T.let([], T::Array[Amend])
          unchanged = T.let([], T::Array[RunnerFamily::Id])
          declared.each_value do |family|
            current = enrolled.family(family.id)
            if current.nil?
              enrolls << Enroll.new(family: family)
              next
            end

            amend = amend(family, current, plan.generation)
            amend ? amends << amend : unchanged << family.id
          end
          undeclared = enrolled.families.reject { |family| declared.key?(family.id) || family.id == management.management.id }
          fleets, others = undeclared.partition { |family| plan.generation.speaks_for?(family.id, held_by: family.fleet) }
          retires = fleets.map { |family| Retire.new(id: family.id, slots: family.slots.map { |slot| enrolled_slot(slot) }) }
          new(host: host, generation: plan.generation, host_declared: true, enrolls: enrolls, amends: amends, retires: retires,
            unchanged: unchanged, another_owners: others.map { |family| AnotherOwners.new(id: family.id) }, groups: group_states,
            management: management)
        end

        # How a family's role reads in a line: its address at its version,
        # or for a builtin its labels — the build host's name going
        # without saying, as in the pools file — and its confinement.
        #
        # @param family [Plan::Family]
        # @return [String]
        sig { params(family: Plan::Family).returns(String) }
        def role_clause(family)
          role = family.role
          address = role.address
          labels = "labels #{role.labels.join(",")}"
          shape = if address
            "role #{address}"
          elsif family.builtin == RunnerRole::BUILD_HOST_NAME
            labels
          else
            "role #{family.builtin}, #{labels}"
          end
          role.confined ? "#{shape}, confined" : shape
        end

        # How a group stands at GitHub against the plan: absent, or each
        # way its visibility, pins and selection differ, as observed. One
        # reading for a host's frame and the deployer's preview alike.
        #
        # @param group [Plan::Group]
        # @param current [Enrolled::Group, nil] GitHub's record; nil when absent
        # @param fleet [String] the fleet whose deploy owns the group
        # @return [GroupState]
        sig { params(group: Plan::Group, current: T.nilable(Enrolled::Group), fleet: String).returns(GroupState) }
        def group_state(group, current, fleet:)
          return GroupState.new(group: group, fleet: fleet, drift: ["absent at #{group.id.org}"]) if current.nil?

          drift = []
          drift << "visibility #{current.visibility}, not #{group.contract.visibility}" if current.visibility != group.contract.visibility
          if current.workflows.sort != group.contract.workflows.sort
            drift << "pinned to #{current.workflows.empty? ? "nothing" : current.workflows.sort.join(", ")}, not #{group.contract.workflows.sort.join(", ")}"
          end
          if group.contract.visibility == RunnerGroupContract::SELECTED
            lacks = group.repos.reject { |repo| current.repos.any? { |selected| selected.casecmp?(repo) } }
            extra = current.repos.reject { |selected| group.repos.any? { |repo| repo.casecmp?(selected) } }
            drift << "selection lacks #{lacks.join(", ")}" unless lacks.empty?
            drift << "selection has #{extra.join(", ")}" unless extra.empty?
          end
          GroupState.new(group: group, fleet: fleet, drift: drift)
        end

        private

        # How the management slot stands: absent when no family of its id
        # is enrolled; behind when GitHub lists its first slot with other
        # labels than `fleet, host-<name>` (or lists it no more), or when
        # its service runs as someone other than the operator; enrolled
        # otherwise.
        #
        # @param management [Management]
        # @param host_name [HostName] this host's name in the plan
        # @param current [Enrolled::Family, nil] the slot's family as enrolled
        # @param operator [String, nil] the user its service must run as; nil leaves the user unread
        # @return [ManagementSlot]
        sig do
          params(management: Management, host_name: HostName, current: T.nilable(Enrolled::Family), operator: T.nilable(String))
            .returns(ManagementSlot)
        end
        def management_slot(management, host_name, current, operator)
          host = host_name.to_s
          return ManagementSlot.new(management: management, host: host, state: ManagementSlot::State::Absent) if current.nil?

          slot = T.must(current.slots.first)
          behind = []
          labels = slot.labels
          desired = management.labels(host_name)
          if labels.nil?
            behind << "not listed at #{management.fleet}"
          elsif labels.sort != desired.sort
            behind << "labels #{labels.join(",")}, not #{desired.join(",")}"
          end
          behind << "user #{slot.owner}, not #{operator}" if operator && slot.owner && slot.owner != operator
          state = behind.empty? ? ManagementSlot::State::Enrolled : ManagementSlot::State::Behind
          ManagementSlot.new(management: management, host: host, state: state, name: slot.name, behind: behind)
        end

        # @param family [Plan::Family] as the plan declares it
        # @param current [Enrolled::Family] as enrolled
        # @param generation [Plan::Generation]
        # @return [Amend, nil] nil when the family is as the plan declares it
        sig { params(family: Plan::Family, current: Enrolled::Family, generation: Plan::Generation).returns(T.nilable(Amend)) }
        def amend(family, current, generation)
          changes = role_changes(family.role, current)
          naming = naming_of(current)
          kept = current.slots.select { |slot| slot.number <= family.slots }.map { |slot| enrolled_slot(slot) }
          dropped = current.slots.select { |slot| slot.number > family.slots }.map { |slot| enrolled_slot(slot) }
          enrolled_numbers = current.slots.map(&:number)
          added = (1..family.slots).reject { |number| enrolled_numbers.include?(number) }.map do |number|
            Slot.new(id: family.id.at_slot(number), name: naming.slot_name(number), dir: naming.slot_dir(number), enrolled: false)
          end
          stamp = stamp_change(current, generation)
          return nil if changes.empty? && added.empty? && dropped.empty? && stamp.nil?

          Amend.new(family: family, kept: kept, added: added, dropped: dropped, changes: changes, stamp: stamp)
        end

        # What moved under the slots: the role's address or version, the
        # labels, the confinement — each as the plan reads against the
        # record and GitHub.
        #
        # @param role [Plan::Role]
        # @param current [Enrolled::Family]
        # @return [Array<String>]
        sig { params(role: Plan::Role, current: Enrolled::Family).returns(T::Array[String]) }
        def role_changes(role, current)
          changes = []
          desired = role.address
          recorded = current.address
          recorded_at = recorded && current.version ? recorded.at(T.must(current.version)) : recorded
          if desired.to_s != recorded_at.to_s
            changes << "role #{recorded_at || "builtin (labels #{(current.labels || []).join(",")})"} → #{desired || "builtin (labels #{role.labels.join(",")})"}"
          end
          labels = current.labels
          changes << "labels #{labels.join(",")} → #{role.labels.join(",")}" if labels && labels.sort != role.labels.sort
          changes << (role.confined ? "now confined (as #{RunnerRole::Confinement::USER})" : "no longer confined") if role.confined != current.confined?
          changes
        end

        # @param current [Enrolled::Family]
        # @param generation [Plan::Generation]
        # @return [String, nil] what the record gains, when it does not already say this generation
        sig { params(current: Enrolled::Family, generation: Plan::Generation).returns(T.nilable(String)) }
        def stamp_change(current, generation)
          return nil if current.fleet == generation.fleet && current.generation == generation.version

          was = current.fleet ? "#{current.fleet}@#{current.generation || SlotRegistration::UNRECORDED_GENERATION}" : "no fleet"
          "record #{was} → #{generation}"
        end

        # @param slot [Enrolled::Slot]
        # @return [Slot] the slot as a transition names it
        sig { params(slot: Enrolled::Slot).returns(Slot) }
        def enrolled_slot(slot)
          Slot.new(id: slot.id, name: slot.name, dir: slot.dir, enrolled: true)
        end

        # The family's naming, from its enrolled slots: the base their
        # names share and the stem their dirs share (RunnerSlots).
        #
        # @param current [Enrolled::Family]
        # @return [Dev::RunnerSlots]
        sig { params(current: Enrolled::Family).returns(RunnerSlots) }
        def naming_of(current)
          first = T.must(current.slots.first)
          RunnerSlots.new(base: RunnerSlots.base_of(first.name), dir: RunnerSlots.base_of(first.dir))
        end
      end

      # @param host [String]
      # @param generation [Plan::Generation]
      # @param host_declared [Boolean] whether the plan declares the host
      # @param enrolls [Array<Enroll>]
      # @param amends [Array<Amend>]
      # @param retires [Array<Retire>]
      # @param unchanged [Array<Dev::RunnerFamily::Id>]
      # @param another_owners [Array<AnotherOwners>]
      # @param groups [Array<GroupState>]
      # @param management [ManagementSlot, nil] the fleet's management slot here; nil on a host the plan does not declare
      sig do
        params(
          host: String, generation: Plan::Generation, host_declared: T::Boolean, enrolls: T::Array[Enroll], amends: T::Array[Amend],
          retires: T::Array[Retire], unchanged: T::Array[RunnerFamily::Id], another_owners: T::Array[AnotherOwners], groups: T::Array[GroupState],
          management: T.nilable(ManagementSlot),
        ).void
      end
      def initialize(host:, generation:, host_declared:, enrolls: [], amends: [], retires: [], unchanged: [], another_owners: [], groups: [],
        management: nil)
        @host = host
        @generation = generation
        @host_declared = host_declared
        @enrolls = T.let(enrolls.sort_by { |change| change.id.to_s }.freeze, T::Array[Enroll])
        @amends = T.let(amends.sort_by { |change| change.id.to_s }.freeze, T::Array[Amend])
        @retires = T.let(retires.sort_by { |change| change.id.to_s }.freeze, T::Array[Retire])
        @unchanged = T.let(unchanged.sort_by(&:to_s).freeze, T::Array[RunnerFamily::Id])
        @another_owners = T.let(another_owners.sort_by { |family| family.id.to_s }.freeze, T::Array[AnotherOwners])
        @groups = T.let(groups.sort_by { |state| state.id.to_s }.freeze, T::Array[GroupState])
        @management = management
      end

      # The fleet's management slot on this host, observed and never
      # transitioned; nil on a host the plan does not declare.
      sig { returns(T.nilable(ManagementSlot)) }
      attr_reader :management

      # Whether the plan declares this host at all.
      sig { returns(T::Boolean) }
      def host_declared?
        @host_declared
      end

      # Whether there is nothing to do: the host is as the plan declares.
      # A group's drift is not this host's to do (GroupState).
      sig { returns(T::Boolean) }
      def empty?
        @enrolls.empty? && @amends.empty? && @retires.empty?
      end

      # The ids the diff touches, every transition's — another owner's
      # family is touched by none.
      #
      # @return [Array<Dev::RunnerFamily::Id>]
      sig { returns(T::Array[RunnerFamily::Id]) }
      def ids
        (@enrolls.map(&:id) + @amends.map(&:id) + @retires.map(&:id)).sort_by(&:to_s)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@host, @generation, @host_declared, @enrolls, @amends, @retires, @unchanged, @another_owners, @groups, @management]
      end
    end
  end
end
