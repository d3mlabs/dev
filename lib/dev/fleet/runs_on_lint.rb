# typed: strict
# frozen_string_literal: true

require "dev/value_equality"
require_relative "inventory"
require_relative "inventory_reader"
require_relative "workflow_demands"

module Dev
  module Fleet
    # An adopter's workflows held against the fleet (plans#105 phase 3,
    # dev#1085): every demand its workflows make of self-hosted runners
    # (WorkflowDemands) against the pools of `<owner>/fleet` whose jobs
    # may come from the repo (Inventory#serving, off the fleet's latest
    # deploy record — InventoryReader). A demand is served when one pool
    # reaching the repo carries every label it names, as GitHub routes a
    # job to one runner carrying them all; one nothing serves is named
    # with the pool to ask for — the one carrying the labels whose
    # `repos:` lacks the repo — or, when no pool carries them, as a label
    # the fleet has no pool for. A demand whose labels are decided at run
    # time is reported, not judged.
    #
    # A repo in no fleet — an owner with no `fleet` repo, or one never
    # deployed — is a notice, not a failure: the lint has nothing to hold
    # the workflows against, and says so. The adopter declares nothing;
    # the fleet is found as the repo owner's and nowhere else.
    class RunsOnLint
      extend T::Sig

      # A demand no pool reaching the repo serves; the message names the
      # fleet and, when one carries the labels, the pool.
      class UnservedDemandError < RuntimeError; end

      # Glyphs are the Ui's markup (`{{v}}`), rendered by the shell.
      SERVED_GLYPH = "{{v}}"
      UNSERVED_GLYPH = "{{x}}"
      DYNAMIC_GLYPH = "{{?}}"

      # One demand's judgement against the pools reaching the repo.
      class Verdict
        extend T::Sig
        extend T::Helpers
        include Dev::ValueEquality::Derived
        abstract!
        sealed!

        sig { returns(WorkflowDemands::Demand) }
        attr_reader :demand

        # @param demand [WorkflowDemands::Demand]
        sig { params(demand: WorkflowDemands::Demand).void }
        def initialize(demand:)
          @demand = demand
        end

        # @return [String] one line, glyph first, as the lint prints it
        sig { abstract.returns(String) }
        def line; end
      end

      # A pool reaching the repo carries every label.
      class Served < Verdict
        # The pools reaching the repo that carry them all.
        sig { returns(T::Array[Inventory::Pool]) }
        attr_reader :pools

        # @param demand [WorkflowDemands::Demand]
        # @param pools [Array<Inventory::Pool>] never empty
        sig { params(demand: WorkflowDemands::Demand, pools: T::Array[Inventory::Pool]).void }
        def initialize(demand:, pools:)
          super(demand: demand)
          @pools = pools
        end

        sig { override.returns(String) }
        def line
          "#{SERVED_GLYPH} #{demand} — #{labels_phrase(demand)} on #{pools.map { |pool| pool.id.to_s }.join(", ")}"
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [demand, pools]
        end

        private

        # @param demand [WorkflowDemands::Demand]
        # @return [String] the labels quoted, or what `self-hosted` alone asks
        sig { params(demand: WorkflowDemands::Demand).returns(String) }
        def labels_phrase(demand)
          demand.labels.empty? ? "self-hosted alone, any slot" : demand.labels.map { |label| "`#{label}`" }.join(" + ")
        end
      end

      # A label decided at run time: nothing to hold against the fleet.
      class Dynamic < Verdict
        sig { override.returns(String) }
        def line
          "#{DYNAMIC_GLYPH} #{demand} — labels decided at run time (#{demand.labels.join(", ")}); not checked"
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [demand]
        end
      end

      # No pool reaching the repo carries every label.
      class Unserved < Verdict
        # The pools of the fleet that carry every label but take no job
        # of the repo: the ones to ask for.
        sig { returns(T::Array[Inventory::Pool]) }
        attr_reader :candidates

        sig { returns(String) }
        attr_reader :repo

        sig { returns(String) }
        attr_reader :fleet

        # @param demand [WorkflowDemands::Demand]
        # @param repo [String] "owner/repo"
        # @param fleet [String] "owner/fleet"
        # @param candidates [Array<Inventory::Pool>]
        sig { params(demand: WorkflowDemands::Demand, repo: String, fleet: String, candidates: T::Array[Inventory::Pool]).void }
        def initialize(demand:, repo:, fleet:, candidates:)
          super(demand: demand)
          @repo = repo
          @fleet = fleet
          @candidates = candidates
        end

        sig { override.returns(String) }
        def line
          "#{UNSERVED_GLYPH} #{demand} — #{reason}"
        end

        # Why, and what to ask for: the fleet always, the pool when one
        # carries the labels.
        #
        # @return [String]
        sig { returns(String) }
        def reason
          labels = demand.labels.map { |label| "`#{label}`" }.join(" + ")
          pools = candidates.map { |pool| "pool #{pool.id}" }.join(", ")
          if demand.labels.empty?
            "self-hosted alone, and no pool of #{fleet} takes a job of #{repo} — ask #{fleet} to add #{repo} to a pool's `repos:`#{" (#{pools})" if candidates.any?}"
          elsif candidates.any?
            "#{labels} is carried by #{pools} of #{fleet}, which takes no job of #{repo} — ask #{fleet} to add #{repo} to the pool's `repos:`"
          else
            "no pool of #{fleet} carries #{labels} — ask #{fleet} for one"
          end
        end

        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [demand, repo, fleet, candidates]
        end
      end

      # What the lint found for a repo: the fleet as read, and — when
      # there is one to hold the workflows against — one verdict per
      # demand, in workflow order.
      class Report
        extend T::Sig

        sig { returns(String) }
        attr_reader :repo

        sig { returns(InventoryReader::Reading) }
        attr_reader :reading

        sig { returns(T::Array[Verdict]) }
        attr_reader :verdicts

        # @param repo [String] "owner/repo"
        # @param reading [InventoryReader::Reading]
        # @param verdicts [Array<Verdict>] empty when the repo is in no fleet
        sig { params(repo: String, reading: InventoryReader::Reading, verdicts: T::Array[Verdict]).void }
        def initialize(repo:, reading:, verdicts:)
          @repo = repo
          @reading = reading
          @verdicts = verdicts
        end

        # The fleet to hold the workflows against; nil for a repo in no fleet.
        #
        # @return [Inventory, nil]
        sig { returns(T.nilable(Inventory)) }
        def inventory
          reading = @reading
          reading.inventory if reading.is_a?(InventoryReader::Deployed)
        end

        # Why the repo is in no fleet; nil when it is in one.
        #
        # @return [String, nil]
        sig { returns(T.nilable(String)) }
        def notice
          case (reading = @reading)
          when InventoryReader::Deployed then nil
          when InventoryReader::NoFleetRepo then "#{@repo} is in no fleet: its owner has no #{reading.fleet} this login can see; nothing to hold its workflows against"
          when InventoryReader::NotDeployed then "#{@repo} is in no fleet: #{reading.fleet} has not deployed its runners; nothing to hold its workflows against"
          else T.absurd(reading)
          end
        end

        # @return [Array<Unserved>] the demands nothing serves
        sig { returns(T::Array[Unserved]) }
        def unserved
          @verdicts.grep(Unserved)
        end

        # Refuse when any demand is unserved, naming each with the fleet
        # and the pool to ask for.
        #
        # @return [void]
        # @raise [UnservedDemandError]
        sig { void }
        def assert_served!
          failing = unserved
          return if failing.empty?

          raise UnservedDemandError, "#{@repo}'s workflows ask for what no pool reaching it serves: #{failing.map { |verdict| "#{verdict.demand}: #{verdict.reason}" }.join("; ")}"
        end
      end

      # @param demands [WorkflowDemands] the repo's workflows
      # @param inventories [InventoryReader] the fleet's deploy record
      sig { params(demands: WorkflowDemands, inventories: InventoryReader).void }
      def initialize(demands:, inventories:)
        @demands = demands
        @inventories = inventories
      end

      # Hold the repo's workflows against its owner's fleet.
      #
      # @param repo [String] "owner/repo"
      # @return [Report]
      # @raise [WorkflowDemands::MalformedWorkflowError]
      # @raise [RoleDeclarations::ReadError]
      # @raise [InventoryReader::Error]
      sig { params(repo: String).returns(Report) }
      def check(repo:)
        reading = @inventories.read(T.must(repo.split("/").first))
        return Report.new(repo: repo, reading: reading, verdicts: []) unless reading.is_a?(InventoryReader::Deployed)

        inventory = reading.inventory
        reaching = inventory.serving(repo)
        verdicts = @demands.read.map { |demand| judge(demand, repo: repo, inventory: inventory, reaching: reaching) }
        Report.new(repo: repo, reading: reading, verdicts: verdicts)
      end

      private

      # @param demand [WorkflowDemands::Demand]
      # @param repo [String]
      # @param inventory [Inventory]
      # @param reaching [Array<Inventory::Pool>] the pools taking the repo's jobs
      # @return [Verdict]
      sig { params(demand: WorkflowDemands::Demand, repo: String, inventory: Inventory, reaching: T::Array[Inventory::Pool]).returns(Verdict) }
      def judge(demand, repo:, inventory:, reaching:)
        return Dynamic.new(demand: demand) if demand.dynamic?

        serving = reaching.select { |pool| carries_all?(pool, demand.labels) }
        return Served.new(demand: demand, pools: serving) if serving.any?

        candidates = (inventory.pools - reaching).select { |pool| carries_all?(pool, demand.labels) }
        Unserved.new(demand: demand, repo: repo, fleet: inventory.fleet, candidates: candidates)
      end

      # @param pool [Inventory::Pool]
      # @param labels [Array<String>]
      # @return [Boolean] whether the pool's slots carry every label (any slot, for none)
      sig { params(pool: Inventory::Pool, labels: T::Array[String]).returns(T::Boolean) }
      def carries_all?(pool, labels)
        labels.all? { |label| pool.serves_label?(label) }
      end
    end
  end
end
