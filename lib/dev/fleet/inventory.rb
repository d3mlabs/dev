# typed: strict
# frozen_string_literal: true

require "dev/runner_family/id"
require "dev/runner_group_contract"
require "dev/value_equality"
require_relative "plan"

module Dev
  module Fleet
    # The pools a fleet's deploy puts on its hosts, as the deploy record
    # carries them for a repo to read (plans#105, dev#1085): the fleet,
    # the generation, and one pool per family id across the plan's hosts
    # — the labels its slots advertise, and whose jobs it takes. An org
    # pool takes the jobs its runner group admits: the group's selection
    # (`repos:`) when the group is `selected`, every repo of the org when
    # it is open; a repo-scoped pool (a lane, a build host) takes its one
    # repo's. Where the slots sit is the hosts' business, and none of it
    # is here.
    #
    # The deploy record is the fleet's inventory: the `runners` publisher
    # writes the inventory into the record's facts beside the hosts'
    # runs, and an adopter's `dev ci lint` reads it off `<owner>/fleet`'s
    # latest deploy to hold its workflows' `runs-on` against the pools
    # reaching it (RunsOnLint). Spelled and parsed here alone, so the
    # writer and the reader agree by construction.
    class Inventory
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A record's facts that are not an inventory dev wrote: a missing
      # key, a value of the wrong shape, an id that is no family's.
      class MalformedFactsError < RuntimeError; end

      FLEET_FACT = "fleet"
      GENERATION_FACT = "generation"
      POOLS_FACT = "pools"
      LABELS_KEY = "labels"
      VISIBILITY_KEY = "visibility"
      REPOS_KEY = "repos"

      Facts = T.type_alias { T::Hash[String, T.untyped] }

      # What a value of each shape is called in a refusal.
      SHAPES = T.let({ Hash => "a mapping", Array => "a list", String => "a string" }.freeze, T::Hash[T::Class[T.anything], String])

      # One pool as the record carries it: the family's id, its labels,
      # and whose jobs it takes — GitHub's two visibilities over the repos
      # listed, the way the plan's group spells them.
      class Pool < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :id, RunnerFamily::Id
        const :labels, T::Array[String]
        # RunnerGroupContract::SELECTED (the repos listed) or ALL (every repo of the org).
        const :visibility, String
        const :repos, T::Array[String]

        # Whether a repo's jobs may land on the pool, compared as GitHub
        # does, case-blind: an open pool takes every repo of its org, a
        # selected one those its selection names.
        #
        # @param repo [String] "owner/repo"
        # @return [Boolean]
        sig { params(repo: String).returns(T::Boolean) }
        def serves?(repo)
          return id.org.casecmp?(T.must(repo.split("/").first)) if visibility == RunnerGroupContract::ALL

          repos.any? { |selected| selected.casecmp?(repo) }
        end

        # Whether the pool's slots advertise the label, compared as
        # GitHub routes a `runs-on` demand: case-blind.
        #
        # @param label [String]
        # @return [Boolean]
        sig { params(label: String).returns(T::Boolean) }
        def serves_label?(label)
          labels.any? { |advertised| advertised.casecmp?(label) }
        end

        # @return [String] the id and its labels, as a lint's line names a pool
        sig { returns(String) }
        def to_s
          "#{id} (#{labels.join(", ")})"
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [id, labels, visibility, repos]
        end
      end

      # @return [String] the fleet repo, "owner/fleet"
      sig { returns(String) }
      attr_reader :fleet

      # @return [String] the plan's version
      sig { returns(String) }
      attr_reader :generation

      # Sorted by id.
      sig { returns(T::Array[Pool]) }
      attr_reader :pools

      # @param fleet [String] the fleet repo, "owner/fleet"
      # @param generation [String] the plan's version
      # @param pools [Array<Pool>] in any order
      sig { params(fleet: String, generation: String, pools: T::Array[Pool]).void }
      def initialize(fleet:, generation:, pools:)
        @fleet = fleet
        @generation = generation
        @pools = T.let(pools.sort_by { |pool| pool.id.to_s }.freeze, T::Array[Pool])
      end

      class << self
        extend T::Sig

        # The inventory a plan deploys: one pool per family id over every
        # host, an org family's reach read from its group.
        #
        # @param plan [Plan]
        # @return [Inventory]
        # @raise [Plan::MalformedPlanError] an org family whose group the plan does not declare
        sig { params(plan: Plan).returns(Inventory) }
        def of(plan)
          groups = plan.groups.to_h { |group| [group.id, group] }
          pools = plan.hosts.flat_map(&:families).uniq(&:id).map { |family| pool_of(family, groups) }
          new(fleet: plan.generation.fleet, generation: plan.generation.version, pools: pools)
        end

        # The inventory a deploy record's facts carry.
        #
        # @param facts [Hash{String => Object}] the record's facts (Lifecycle::DeploymentRecord#facts)
        # @return [Inventory]
        # @raise [MalformedFactsError]
        sig { params(facts: Facts).returns(Inventory) }
        def from_facts(facts)
          pools = fetch(facts, POOLS_FACT, Hash).map do |id, body|
            raise MalformedFactsError, "pool #{id} is #{body.inspect}, expected a mapping" unless body.is_a?(Hash)

            visibility = fetch(body, VISIBILITY_KEY, String)
            unless RunnerGroupContract::VISIBILITIES.include?(visibility)
              raise MalformedFactsError, "pool #{id} has visibility #{visibility.inspect}"
            end

            Pool.new(id: family_id(id.to_s), labels: strings(body, LABELS_KEY), visibility: visibility, repos: strings(body, REPOS_KEY))
          end
          new(fleet: fetch(facts, FLEET_FACT, String), generation: fetch(facts, GENERATION_FACT, String), pools: pools)
        end

        # Whether a record's facts carry an inventory at all: a deploy
        # recorded before the inventory rode along, or by a publisher that
        # keeps none, has no pools to read.
        #
        # @param facts [Hash{String => Object}]
        # @return [Boolean]
        sig { params(facts: Facts).returns(T::Boolean) }
        def carried_by?(facts)
          facts[POOLS_FACT].is_a?(Hash)
        end

        private

        # @param family [Plan::Family]
        # @param groups [Hash{Dev::RunnerFamily::Id => Plan::Group}] the plan's groups by id
        # @return [Pool]
        # @raise [Plan::MalformedPlanError]
        sig { params(family: Plan::Family, groups: T::Hash[RunnerFamily::Id, Plan::Group]).returns(Pool) }
        def pool_of(family, groups)
          unless family.id.org_scoped?
            return Pool.new(id: family.id, labels: family.role.labels, visibility: RunnerGroupContract::SELECTED, repos: [family.id.scope])
          end

          # An org-scoped family id always carries its group (RunnerFamily::Id).
          prefix = T.must(family.id.group_prefix)
          group = groups[prefix]
          raise Plan::MalformedPlanError, "not a fleet plan: family #{family.id} sits in group #{prefix}, which the plan does not declare" if group.nil?

          Pool.new(id: family.id, labels: family.role.labels, visibility: group.contract.visibility, repos: group.repos)
        end

        # A pool's key read back as the family it is.
        #
        # @param text [String]
        # @return [RunnerFamily::Id] a family id
        # @raise [MalformedFactsError] not an id, or one naming a slot or a prefix
        sig { params(text: String).returns(RunnerFamily::Id) }
        def family_id(text)
          id = RunnerFamily::Id.parse(text)
          raise MalformedFactsError, "pool #{text} names a #{id.kind}, not a family (#{RunnerFamily::Id::EXAMPLE})" unless id.family?

          id
        rescue RunnerFamily::Id::MalformedIdError => e
          raise MalformedFactsError, e.message
        end

        # @param mapping [Hash]
        # @param key [String]
        # @param type [Class] what the value must be
        # @return [Object] the value
        # @raise [MalformedFactsError] absent, or of another shape
        sig { params(mapping: T::Hash[T.untyped, T.untyped], key: String, type: T::Class[T.anything]).returns(T.untyped) }
        def fetch(mapping, key, type)
          value = mapping[key]
          return value if value.is_a?(type)

          raise MalformedFactsError, "the deploy record's `#{key}` is #{value.inspect}, expected #{SHAPES.fetch(type)}"
        end

        # @param mapping [Hash]
        # @param key [String]
        # @return [Array<String>]
        # @raise [MalformedFactsError]
        sig { params(mapping: T::Hash[T.untyped, T.untyped], key: String).returns(T::Array[String]) }
        def strings(mapping, key)
          value = fetch(mapping, key, Array)
          raise MalformedFactsError, "the deploy record's `#{key}` lists something other than strings: #{value.inspect}" unless value.all?(String)

          value
        end
      end

      # The fleet's owner: the org or user whose repos the pools serve.
      #
      # @return [String]
      sig { returns(String) }
      def owner
        T.must(@fleet.split("/").first)
      end

      # The pools whose jobs may come from a repo.
      #
      # @param repo [String] "owner/repo"
      # @return [Array<Pool>] in id order
      sig { params(repo: String).returns(T::Array[Pool]) }
      def serving(repo)
        @pools.select { |pool| pool.serves?(repo) }
      end

      # `<owner/fleet>@<version>`: how the record names the generation.
      #
      # @return [String]
      sig { returns(String) }
      def to_s
        "#{@fleet}@#{@generation}"
      end

      # The facts the deploy record carries: the fleet, the generation and
      # the pools by id, each its labels, visibility and repos.
      #
      # @return [Hash{String => Object}]
      sig { returns(Facts) }
      def to_facts
        {
          FLEET_FACT => @fleet,
          GENERATION_FACT => @generation,
          POOLS_FACT => @pools.to_h do |pool|
            [pool.id.to_s, { LABELS_KEY => pool.labels.dup, VISIBILITY_KEY => pool.visibility, REPOS_KEY => pool.repos.dup }]
          end,
        }
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@fleet, @generation, @pools]
      end
    end
  end
end
