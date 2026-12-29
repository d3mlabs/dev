# typed: strict
# frozen_string_literal: true

require "yaml"
require "dev/runner_family/id"
require "dev/runner_group_contract"
require "dev/runner_role"
require "dev/value_equality"
require_relative "host"
require_relative "management"

module Dev
  module Fleet
    # What a fleet deploy ships: the pools file joined with the roles its
    # lock pins, derived by the `fleet` builder into the target's stage as
    # `plan.yml`, and read back on a host by `dev runner plan`/`apply`
    # (plans#105). Per host, its kind (`bare-metal`, Host::KIND), the
    # fleet's management slot on it (`management: <owner/fleet>:fleet`,
    # Management — the deploy's hands there, which `dev runner join` made
    # and the plan observes, dev#1208), the desired families — each by
    # id, with its slot count and its resolved role (labels, confinement,
    # the pinned address the record keeps as `role_address` and
    # `role_version`) — and the host's facts; per runner group, the
    # selection and the workflow pins the GitHub side converges. The
    # generation names the fleet's version and each roles archive's pin,
    # so a record on a host can say which release of the fleet put it
    # there.
    #
    # Spelled and parsed here alone, so the builder writing it and the
    # host reading it agree by construction. `schema:` leads the document:
    # a host whose dev knows a lower schema refuses the plan naming `dev
    # up` on the host, never rewriting a slot it could not read
    # (UnknownSchemaError); schema 2 added the host's kind and management
    # slot. Hosts, families, groups, repos and pins are written sorted, so
    # the plan of a pools file is the same bytes however the file is
    # ordered — its identity is its content.
    class Plan
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A plan whose `schema:` this dev does not know: written by a newer
      # dev, to be read after `dev up` on the host.
      class UnknownSchemaError < RuntimeError; end

      # A document that is not a plan: no `schema:`, a missing block, a
      # value of the wrong shape.
      class MalformedPlanError < RuntimeError; end

      SCHEMA = 2
      FILE_NAME = "plan.yml"

      SCHEMA_KEY = "schema"
      GENERATION_KEY = "generation"
      FLEET_KEY = "fleet"
      VERSION_KEY = "version"
      ROLES_KEY = "roles"
      REPO_KEY = "repo"
      HOSTS_KEY = "hosts"
      KIND_KEY = Host::KIND_KEY
      MANAGEMENT_KEY = "management"
      FAMILIES_KEY = "families"
      SLOTS_KEY = "slots"
      ROLE_KEY = "role"
      ADDRESS_KEY = "address"
      LABELS_KEY = "labels"
      CONFINED_KEY = "confined"
      GROUPS_KEY = "groups"
      VISIBILITY_KEY = "visibility"
      REPOS_KEY = "repos"
      WORKFLOWS_KEY = "workflows"

      Mapping = T.type_alias { T::Hash[T.untyped, T.untyped] }

      # What a value of each shape is called in a refusal.
      SHAPES = T.let(
        { Hash => "a mapping", Array => "a list", String => "a string", Integer => "a whole number" }.freeze,
        T::Hash[T::Class[T.anything], String],
      )

      # One roles archive the generation was built from: the pin's repo
      # and version, under the pin's name.
      class RolePin < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :repo, String
        const :version, String

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [repo, version]
        end
      end

      # The release of the fleet the plan is: the fleet repo, its version,
      # and each roles archive's pin by project name, sorted.
      class Generation < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        # The fleet repo, "owner/repo": whose release this is, and what a
        # slot's record names as the fleet that put it there.
        const :fleet, String
        const :version, String
        const :roles, T::Hash[String, RolePin]

        # The fleet's owner — the org or user the fleet repo belongs to:
        # whose families the plan speaks for on a host (dev#1207).
        #
        # @return [String]
        sig { returns(String) }
        def owner
          T.must(fleet.split("/").first)
        end

        # Whether a family is this fleet's to place: scoped to the fleet's
        # owner (the org of an org-scoped id, the repo's owner of a
        # repo-scoped one, compared as GitHub does, case-blind), or held
        # by this fleet's record whatever its scope. Every other family
        # on a host is another owner's.
        #
        # @param id [Dev::RunnerFamily::Id] the family's id
        # @param held_by [String, nil] the fleet the family's record names; nil for none
        # @return [Boolean]
        sig { params(id: RunnerFamily::Id, held_by: T.nilable(String)).returns(T::Boolean) }
        def speaks_for?(id, held_by:)
          id.org.casecmp?(owner) || held_by == fleet
        end

        # `<owner/fleet>@<version>`: how a record and `dev runner status`
        # name the generation.
        #
        # @return [String]
        sig { returns(String) }
        def to_s
          "#{fleet}@#{version}"
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [fleet, version, roles]
        end
      end

      # A family's role as the host needs it: what its slots advertise,
      # whether the work step runs confined, and — for a pinned role — the
      # address at the version read, which the registration record keeps.
      # A builtin role has no address: it is dev's own, named by the
      # family id's role segment (Family#builtin), its labels the pool's.
      class Role < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :labels, T::Array[String]
        const :confined, T::Boolean
        const :address, T.nilable(RunnerRole::Address::Pinned), default: nil

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [labels, confined, address]
        end
      end

      # One family a host is to carry: its id, how many slots, its role.
      class Family < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :id, RunnerFamily::Id
        const :slots, Integer
        const :role, Role

        # The builtin the family's role is, when it has no address: the
        # id's role segment — a pool's key is its role's name, and a role
        # with no address is one of dev's (RunnerRole::BUILTIN_NAMES).
        #
        # @return [String, nil] nil for a pinned role
        sig { returns(T.nilable(String)) }
        def builtin
          role.address.nil? ? id.role : nil
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [id, slots, role]
        end
      end

      # One host's share of the plan: the host with its facts, and the
      # families it carries, sorted by id — none for a host the fleet
      # declares but puts nothing on.
      class HostPlan < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :host, Host
        const :families, T::Array[Family]

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [host, families]
        end
      end

      # One runner group the GitHub side converges: its prefix id, its
      # contract (visibility and the workflows the pools file admits to
      # it, each pinned at its project's series) and the repos it
      # selects, sorted.
      class Group < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :id, RunnerFamily::Id
        const :contract, RunnerGroupContract
        const :repos, T::Array[String]

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [id, contract, repos]
        end
      end

      sig { returns(Generation) }
      attr_reader :generation

      # Sorted by host name.
      sig { returns(T::Array[HostPlan]) }
      attr_reader :hosts

      # Sorted by id.
      sig { returns(T::Array[Group]) }
      attr_reader :groups

      # Everything is held sorted, so two plans of one content are equal
      # and render to one document however their parts were ordered.
      #
      # @param generation [Generation]
      # @param hosts [Array<HostPlan>] in any order, each's families in any order
      # @param groups [Array<Group>] in any order, each's repos and pins in any order
      sig { params(generation: Generation, hosts: T::Array[HostPlan], groups: T::Array[Group]).void }
      def initialize(generation:, hosts:, groups:)
        @generation = T.let(Generation.new(fleet: generation.fleet, version: generation.version, roles: generation.roles.sort.to_h), Generation)
        @hosts = T.let(hosts.map { |plan| sorted_host(plan) }.sort_by { |plan| plan.host.name }.freeze, T::Array[HostPlan])
        @groups = T.let(groups.map { |group| sorted_group(group) }.sort_by { |group| group.id.to_s }.freeze, T::Array[Group])
      end

      class << self
        extend T::Sig

        # The plan a `plan.yml` holds.
        #
        # @param text [String] the file's bytes
        # @return [Plan]
        # @raise [UnknownSchemaError]
        # @raise [MalformedPlanError]
        sig { params(text: String).returns(Plan) }
        def parse(text)
          document = YAML.safe_load(text)
          raise MalformedPlanError, "not a fleet plan: a mapping led by `#{SCHEMA_KEY}:` is expected, got #{document.inspect}" unless document.is_a?(Hash)

          schema = document[SCHEMA_KEY]
          raise MalformedPlanError, "not a fleet plan: no `#{SCHEMA_KEY}:` leads the document" if schema.nil?
          unless schema == SCHEMA
            raise UnknownSchemaError,
              "the plan is schema #{schema.inspect}, and this dev reads schema #{SCHEMA} — a newer dev wrote it; run `dev up` on this host"
          end

          generation = parse_generation(fetch(document, GENERATION_KEY, Hash))
          management = Management.new(fleet: generation.fleet)
          new(
            generation: generation,
            hosts: fetch(document, HOSTS_KEY, Hash).map { |name, body| parse_host(name.to_s, fetch_mapping(body, "#{HOSTS_KEY}: #{name}"), management) },
            groups: fetch(document, GROUPS_KEY, Hash).map { |id, body| parse_group(id.to_s, fetch_mapping(body, "#{GROUPS_KEY}: #{id}")) },
          )
        rescue Psych::SyntaxError => e
          raise MalformedPlanError, "not a fleet plan: #{e.message}"
        rescue RunnerFamily::Id::MalformedIdError, RunnerRole::Address::MalformedAddressError, Host::InvalidHostError => e
          raise MalformedPlanError, "not a fleet plan: #{e.message}"
        end

        private

        # @param mapping [Hash] the `generation:` block
        # @return [Generation]
        # @raise [MalformedPlanError]
        sig { params(mapping: Mapping).returns(Generation) }
        def parse_generation(mapping)
          roles = fetch(mapping, ROLES_KEY, Hash).to_h do |project, pin|
            pin = fetch_mapping(pin, "#{ROLES_KEY}: #{project}")
            [project.to_s, RolePin.new(repo: fetch(pin, REPO_KEY, String), version: fetch(pin, VERSION_KEY, String))]
          end
          Generation.new(fleet: fetch(mapping, FLEET_KEY, String), version: fetch(mapping, VERSION_KEY, String), roles: roles)
        end

        # @param name [String] the host
        # @param mapping [Hash] its block: the kind, the management slot, the facts and `families:`
        # @param management [Management] the fleet's management slot, which every host's `management:` names
        # @return [HostPlan]
        # @raise [MalformedPlanError]
        sig { params(name: String, mapping: Mapping, management: Management).returns(HostPlan) }
        def parse_host(name, mapping, management)
          kind = fetch(mapping, KIND_KEY, String)
          raise MalformedPlanError, "not a fleet plan: host #{name}: `#{KIND_KEY}: #{kind}` — this dev reads #{Host::KIND} hosts" unless kind == Host::KIND

          named = fetch(mapping, MANAGEMENT_KEY, String)
          unless named == management.to_s
            raise MalformedPlanError,
              "not a fleet plan: host #{name}: `#{MANAGEMENT_KEY}: #{named}` is not the fleet's management slot (#{management})"
          end

          memory = mapping[Host::WSL_MEMORY_KEY]
          memory_gib = memory.nil? ? nil : WslConfig.parse_memory(fetch(mapping, Host::WSL_MEMORY_KEY, String))
          families = fetch(mapping, FAMILIES_KEY, Hash).map do |id, body|
            body = fetch_mapping(body, "#{FAMILIES_KEY}: #{id}")
            family = Family.new(id: family_id(id.to_s), slots: fetch(body, SLOTS_KEY, Integer), role: parse_role(fetch(body, ROLE_KEY, Hash)))
            refuse_unknown_builtin!(family)
            family
          end
          HostPlan.new(host: Host.new(name: name, wsl_memory_gib: memory_gib), families: families)
        rescue WslConfig::MalformedValueError => e
          raise MalformedPlanError, "not a fleet plan: host #{name}: `#{Host::WSL_MEMORY_KEY}:` #{e.message}"
        end

        # A role with no `address:` is one of dev's builtins, named by the
        # family id's role segment; a plan naming any other role there
        # was not written by the builder.
        #
        # @param family [Family]
        # @return [void]
        # @raise [MalformedPlanError]
        sig { params(family: Family).void }
        def refuse_unknown_builtin!(family)
          builtin = family.builtin
          return if builtin.nil? || RunnerRole::BUILTIN_NAMES.include?(builtin)

          raise MalformedPlanError,
            "not a fleet plan: `#{FAMILIES_KEY}: #{family.id}` has a role with no `#{ADDRESS_KEY}:`, and '#{builtin}' is no builtin role " \
              "(#{RunnerRole::BUILTIN_NAMES.join(", ")})"
        end

        # @param mapping [Hash] a family's `role:` block
        # @return [Role]
        # @raise [MalformedPlanError]
        sig { params(mapping: Mapping).returns(Role) }
        def parse_role(mapping)
          labels = fetch(mapping, LABELS_KEY, Array)
          raise MalformedPlanError, "not a fleet plan: `#{LABELS_KEY}:` holds #{labels.inspect}, not labels" unless labels.all?(String)

          confined = mapping[CONFINED_KEY]
          raise MalformedPlanError, "not a fleet plan: `#{CONFINED_KEY}:` is #{confined.inspect}, not true or false" unless [true, false].include?(confined)

          address = mapping[ADDRESS_KEY]
          Role.new(labels: labels, confined: confined, address: address.nil? ? nil : pinned_address(fetch(mapping, ADDRESS_KEY, String)))
        end

        # @param id [String] a group's prefix id
        # @param mapping [Hash] its block
        # @return [Group]
        # @raise [MalformedPlanError]
        sig { params(id: String, mapping: Mapping).returns(Group) }
        def parse_group(id, mapping)
          prefix = RunnerFamily::Id.parse(id)
          raise MalformedPlanError, "not a fleet plan: `#{GROUPS_KEY}: #{id}` is not a group's id (`<org>:<group>`)" unless prefix.group_prefix?

          repos = fetch(mapping, REPOS_KEY, Array)
          workflows = fetch(mapping, WORKFLOWS_KEY, Array)
          unless repos.all?(String) && workflows.all?(String)
            raise MalformedPlanError, "not a fleet plan: `#{GROUPS_KEY}: #{id}` lists something other than repos and workflow pins"
          end

          visibility = fetch(mapping, VISIBILITY_KEY, String)
          unless RunnerGroupContract::VISIBILITIES.include?(visibility)
            raise MalformedPlanError, "not a fleet plan: `#{GROUPS_KEY}: #{id}` has visibility #{visibility.inspect}"
          end

          contract = RunnerGroupContract.new(name: T.must(prefix.group), workflows: workflows, visibility: visibility)
          Group.new(id: prefix, contract: contract, repos: repos)
        end

        # @param text [String] a family's id
        # @return [Dev::RunnerFamily::Id]
        # @raise [MalformedPlanError] an id that is no family's
        sig { params(text: String).returns(RunnerFamily::Id) }
        def family_id(text)
          id = RunnerFamily::Id.parse(text)
          return id if id.family?

          raise MalformedPlanError, "not a fleet plan: `#{FAMILIES_KEY}: #{text}` is not a family's id (#{RunnerFamily::Id::SHAPE})"
        end

        # @param text [String] a role's address
        # @return [Dev::RunnerRole::Address::Pinned]
        # @raise [MalformedPlanError] an address in the repo form, which a plan never writes
        sig { params(text: String).returns(RunnerRole::Address::Pinned) }
        def pinned_address(text)
          address = RunnerRole::Address.parse(text)
          return address if address.is_a?(RunnerRole::Address::Pinned)

          raise MalformedPlanError, "not a fleet plan: `#{ADDRESS_KEY}: #{text}` is not a pinned role's address (<project>:<name>@<version>)"
        end

        # @param mapping [Hash]
        # @param key [String]
        # @param type [Class] what the value must be: one of SHAPES' keys
        # @return [Object] the value
        # @raise [MalformedPlanError] absent, or of another shape
        sig { params(mapping: Mapping, key: String, type: T::Class[T.anything]).returns(T.untyped) }
        def fetch(mapping, key, type)
          value = mapping[key]
          return value if value.is_a?(type)

          raise MalformedPlanError, "not a fleet plan: `#{key}:` is #{value.inspect}, expected #{SHAPES.fetch(type)}"
        end

        # @param value [Object]
        # @param at [String] the path, for the message
        # @return [Hash]
        # @raise [MalformedPlanError]
        sig { params(value: T.untyped, at: String).returns(Mapping) }
        def fetch_mapping(value, at)
          return value if value.is_a?(Hash)

          raise MalformedPlanError, "not a fleet plan: `#{at}:` is #{value.inspect}, expected a mapping"
        end
      end

      # The fleet's management slot, the same on every host of the plan.
      #
      # @return [Management]
      sig { returns(Management) }
      def management
        Management.new(fleet: @generation.fleet)
      end

      # The plan as `plan.yml` spells it. The document's lists are the
      # plan's own copies: two families of one role share its labels, and
      # Psych writes a shared object once and an anchor after.
      #
      # @return [String]
      sig { returns(String) }
      def render
        YAML.dump(to_h)
      end

      # The document, keys in the order the file reads.
      #
      # @return [Hash]
      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        {
          SCHEMA_KEY => SCHEMA,
          GENERATION_KEY => {
            FLEET_KEY => @generation.fleet,
            VERSION_KEY => @generation.version,
            ROLES_KEY => @generation.roles.transform_values { |pin| { REPO_KEY => pin.repo, VERSION_KEY => pin.version } },
          },
          HOSTS_KEY => @hosts.to_h { |plan| [plan.host.name, host_document(plan)] },
          GROUPS_KEY => @groups.to_h { |group| [group.id.to_s, group_document(group)] },
        }
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@generation, @hosts, @groups]
      end

      private

      # @param plan [HostPlan]
      # @return [HostPlan] its families by id
      sig { params(plan: HostPlan).returns(HostPlan) }
      def sorted_host(plan)
        HostPlan.new(host: plan.host, families: plan.families.sort_by { |family| family.id.to_s })
      end

      # @param group [Group]
      # @return [Group] its repos and its contract's pins sorted
      sig { params(group: Group).returns(Group) }
      def sorted_group(group)
        contract = RunnerGroupContract.new(name: group.contract.name, workflows: group.contract.workflows.sort, visibility: group.contract.visibility)
        Group.new(id: group.id, contract: contract, repos: group.repos.sort)
      end

      # @param plan [HostPlan]
      # @return [Hash] the host's kind and management slot, its facts, then its families by id
      sig { params(plan: HostPlan).returns(T::Hash[String, T.untyped]) }
      def host_document(plan)
        families = plan.families.to_h { |family| [family.id.to_s, { SLOTS_KEY => family.slots, ROLE_KEY => role_document(family.role) }] }
        { KIND_KEY => Host::KIND, MANAGEMENT_KEY => management.to_s }.merge(plan.host.facts).merge(FAMILIES_KEY => families)
      end

      # @param role [Role]
      # @return [Hash] the address first, when the role has one
      sig { params(role: Role).returns(T::Hash[String, T.untyped]) }
      def role_document(role)
        address = role.address
        document = T.let({}, T::Hash[String, T.untyped])
        document[ADDRESS_KEY] = address.to_s if address
        document.merge(LABELS_KEY => role.labels.dup, CONFINED_KEY => role.confined)
      end

      # @param group [Group]
      # @return [Hash]
      sig { params(group: Group).returns(T::Hash[String, T.untyped]) }
      def group_document(group)
        { VISIBILITY_KEY => group.contract.visibility, REPOS_KEY => group.repos.dup, WORKFLOWS_KEY => group.contract.workflows.dup }
      end
    end
  end
end
