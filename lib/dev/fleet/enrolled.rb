# typed: strict
# frozen_string_literal: true

require "dev/runner_discovery"
require "dev/runner_family/id"
require "dev/runner_registry"
require "dev/runner_role"
require "dev/slot_registration"
require "dev/value_equality"

module Dev
  module Fleet
    # This host's enrollments as the fleet reads them (plans#105): the
    # families the slots' records answer to, each slot by ordinal with its
    # dir, its runner name and its record, and what GitHub lists for it.
    # What `dev runner plan` holds the plan against and `dev runner apply`
    # acts on — by the same ids `dev runner unregister` resolves
    # (RunnerDiscovery#ids), so a slot named in the diff is the slot the
    # verb takes.
    #
    # A family's shape as enrolled is read from its first slot's record
    # (one `register` or `apply` writes them all) and GitHub's labels on
    # its first listed slot: the role's address and version, whether its
    # work step is confined, the fleet and generation that hold it. A
    # family from before the record was kept, or one GitHub has lost, has
    # less to say, and the diff says what it can.
    class Enrolled
      extend T::Sig
      include Dev::ValueEquality::Derived

      # One slot: where it is, what it is called, what it recorded, and
      # what GitHub lists for it (nil when GitHub has lost it). `owner` is
      # the user whose dir it is — the one its service runs as — and
      # `agent_id` the registration's id (RunnerDiscovery::Enrollment);
      # nil on either when the slot was made by a reader that does not
      # know (a test's), so the diff reads nothing from them then.
      class Slot < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :id, RunnerFamily::Id
        const :name, String
        const :dir, String
        const :scope, String
        const :registration, T.nilable(SlotRegistration), default: nil
        const :labels, T.nilable(T::Array[String]), default: nil
        const :owner, T.nilable(String), default: nil
        const :agent_id, T.nilable(Integer), default: nil

        # The slot's ordinal within its family.
        sig { returns(Integer) }
        def number
          T.must(id.slot)
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [id, name, dir, scope, registration, labels, owner, agent_id]
        end
      end

      # One family as enrolled: its id and its slots, ordinal order.
      class Family
        extend T::Sig
        include Dev::ValueEquality::Derived

        sig { returns(RunnerFamily::Id) }
        attr_reader :id

        sig { returns(T::Array[Slot]) }
        attr_reader :slots

        # @param id [Dev::RunnerFamily::Id] the family's id
        # @param slots [Array<Slot>] in any order
        sig { params(id: RunnerFamily::Id, slots: T::Array[Slot]).void }
        def initialize(id:, slots:)
          @id = id
          @slots = T.let(slots.sort_by(&:number).freeze, T::Array[Slot])
        end

        # The record the family's slots share: the first slot's; nil when
        # no slot keeps one.
        sig { returns(T.nilable(SlotRegistration)) }
        def registration
          @slots.filter_map(&:registration).first
        end

        # The labels the family advertises: the first listed slot's; nil
        # when GitHub lists none of its slots.
        sig { returns(T.nilable(T::Array[String])) }
        def labels
          @slots.filter_map(&:labels).first
        end

        # Whether the family's work step runs confined, as its record says.
        sig { returns(T::Boolean) }
        def confined?
          !registration&.confined_as.nil?
        end

        # The address the family's role was read at, as recorded (no ref);
        # nil for a build host or a record from before it was kept.
        sig { returns(T.nilable(RunnerRole::Address)) }
        def address
          registration&.role_address
        end

        # The declaring project's version the family was registered at.
        sig { returns(T.nilable(String)) }
        def version
          registration&.role_version
        end

        # The fleet that holds the family, "owner/repo"; nil for a human's.
        sig { returns(T.nilable(String)) }
        def fleet
          registration&.fleet
        end

        # The generation the family was last applied at.
        sig { returns(T.nilable(String)) }
        def generation
          registration&.generation
        end

        # The scope the slots are enrolled at.
        sig { returns(String) }
        def scope
          T.must(@slots.first).scope
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [@id, @slots]
        end
      end

      # One runner group as GitHub has it: what it pins, its visibility,
      # and the repos it selects.
      class Group < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :id, RunnerFamily::Id
        const :visibility, String
        const :workflows, T::Array[String]
        const :repos, T::Array[String]

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [id, visibility, workflows, repos]
        end
      end

      # Reads a runner group as GitHub has it — the one read a host's
      # frame and the fleet's deployer share, so both hold a group against
      # the plan the same way.
      class GroupReader
        extend T::Sig

        # @param registry [#group, #group_repositories] the GitHub boundary; T.untyped so tests fake it
        sig { params(registry: T.untyped).void }
        def initialize(registry:)
          @registry = registry
        end

        # @param id [Dev::RunnerFamily::Id] a group's prefix id, `<org>:<group>`
        # @return [Group, nil] the group as GitHub has it; nil when the org has none of that name
        # @raise [Dev::RunnerRegistry::QueryError] when GitHub cannot be asked
        sig { params(id: RunnerFamily::Id).returns(T.nilable(Group)) }
        def read(id)
          org = id.org
          group = @registry.group(org: org, name: T.must(id.group))
          return nil unless group

          repos = group.selected? ? @registry.group_repositories(org: org, group_id: group.id).map(&:full_name) : []
          Group.new(id: id, visibility: group.visibility, workflows: group.selected_workflows, repos: repos)
        end
      end

      # Reads the host: every enrollment RunnerDiscovery finds, GitHub's
      # record of each, and the runner groups asked for.
      class Reader
        extend T::Sig

        # @param discovery [Dev::RunnerDiscovery] this host's enrollments, wherever the host rule puts them
        # @param registry [#find, #group, #group_repositories] the GitHub boundary; T.untyped so tests fake it
        sig { params(discovery: RunnerDiscovery, registry: T.untyped).void }
        def initialize(discovery:, registry:)
          @discovery = discovery
          @registry = registry
          @groups = T.let(GroupReader.new(registry:), GroupReader)
        end

        # @return [Enrolled] this host's families
        # @raise [Dev::RunnerRegistry::QueryError] when GitHub cannot be asked
        sig { returns(Enrolled) }
        def read
          slots = @discovery.ids.map do |enrollment, id|
            runner = @registry.find(scope: enrollment.scope, name: enrollment.name)
            Slot.new(
              id: id, name: enrollment.name, dir: enrollment.dir, scope: enrollment.scope,
              registration: SlotRegistration.read(enrollment.dir), labels: runner&.custom_labels,
              owner: enrollment.owner, agent_id: enrollment.agent_id,
            )
          end
          Enrolled.of(slots)
        end

        # @param id [Dev::RunnerFamily::Id] a group's prefix id, `<org>:<group>`
        # @return [Group, nil] the group as GitHub has it; nil when the org has none of that name
        # @raise [Dev::RunnerRegistry::QueryError] when GitHub cannot be asked
        sig { params(id: RunnerFamily::Id).returns(T.nilable(Group)) }
        def group(id)
          @groups.read(id)
        end
      end

      sig { returns(T::Array[Family]) }
      attr_reader :families

      class << self
        extend T::Sig

        # The families the slots form, one per family id, sorted by id.
        #
        # @param slots [Array<Slot>]
        # @return [Enrolled]
        sig { params(slots: T::Array[Slot]).returns(Enrolled) }
        def of(slots)
          families = slots.group_by { |slot| slot.id.family }.map { |id, members| Family.new(id: id, slots: members) }
          new(families: families)
        end
      end

      # @param families [Array<Family>]
      sig { params(families: T::Array[Family]).void }
      def initialize(families:)
        @families = T.let(families.sort_by { |family| family.id.to_s }.freeze, T::Array[Family])
      end

      # @param id [Dev::RunnerFamily::Id] a family's id
      # @return [Family, nil]
      sig { params(id: RunnerFamily::Id).returns(T.nilable(Family)) }
      def family(id)
        @families.find { |family| family.id == id }
      end

      # The fleet this host was deployed by: the one its records name.
      # nil when no record names one — a host no fleet has applied to.
      sig { returns(T.nilable(String)) }
      def fleet
        @families.filter_map(&:fleet).first
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@families]
      end
    end
  end
end
