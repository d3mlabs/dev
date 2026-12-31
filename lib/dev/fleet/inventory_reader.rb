# typed: strict
# frozen_string_literal: true

require "json"
require "uri"
require "dev/lifecycle/deployment_record"
require "dev/lifecycle/deployment_state"
require "dev/lifecycle/gh"
require_relative "inventory"

module Dev
  module Fleet
    # The fleet an owner runs, read off its deploy record (dev#1085): the
    # fleet of `<owner>/fleet` — that repo and nowhere else; an adopter
    # declares nothing — is the latest deployment of its `runners`
    # channel, and the inventory rides in the record's facts (Publisher).
    # Read through `gh` as the current login, so a repo in an org whose
    # fleet the login cannot see reads as a repo in no fleet.
    #
    # Three readings, and a lint treats only the first as a fleet to hold
    # workflows against: the inventory; an owner with no `fleet` repo
    # (NoFleetRepo); a fleet repo whose `runners` channel was never
    # deployed, or last deployed by a dev that recorded no inventory
    # (NotDeployed). A record that carries pools dev cannot read is an
    # error — someone wrote it, and it must be found.
    class InventoryReader
      extend T::Sig

      class Error < RuntimeError; end

      # `gh api` failed for a reason other than the repo's absence.
      class ApiError < Error; end

      # The forge's deployment is not a list of records, or a record's
      # inventory is malformed.
      class MalformedRecordError < Error; end

      # The name every owner's fleet repo has.
      FLEET_REPO_NAME = "fleet"
      # The channel the fleet deploys on (Publisher::CHANNEL, without the
      # publisher's requires).
      CHANNEL = "runners"
      # What `gh api` says of a repo the login cannot see.
      HTTP_NOT_FOUND = /HTTP 404/

      # What the reader found for an owner.
      class Reading
        extend T::Sig
        extend T::Helpers
        abstract!
        sealed!

        # @return [String] the fleet repo asked, "owner/fleet"
        sig { returns(String) }
        attr_reader :fleet

        # @param fleet [String]
        sig { params(fleet: String).void }
        def initialize(fleet:)
          @fleet = fleet
        end
      end

      # The fleet's latest deploy carries an inventory.
      class Deployed < Reading
        sig { returns(Inventory) }
        attr_reader :inventory

        # @param inventory [Inventory]
        sig { params(inventory: Inventory).void }
        def initialize(inventory:)
          super(fleet: inventory.fleet)
          @inventory = inventory
        end
      end

      # The owner has no `fleet` repo the login can see.
      class NoFleetRepo < Reading; end

      # The fleet repo exists, but no deploy of its `runners` channel
      # records an inventory.
      class NotDeployed < Reading; end

      # @param gh [Lifecycle::Gh] as the current login
      sig { params(gh: Lifecycle::Gh).void }
      def initialize(gh:)
        @gh = gh
      end

      # The inventory `<owner>/fleet` last deployed.
      #
      # @param owner [String] the adopting repo's owner
      # @return [Reading]
      # @raise [ApiError]
      # @raise [MalformedRecordError]
      sig { params(owner: String).returns(Reading) }
      def read(owner)
        fleet = "#{owner}/#{FLEET_REPO_NAME}"
        query = URI.encode_www_form("environment" => CHANNEL, "per_page" => 1)
        deployments = list("repos/#{fleet}/deployments?#{query}")
        return NoFleetRepo.new(fleet: fleet) if deployments.nil?

        latest = deployments.first
        return NotDeployed.new(fleet: fleet) if latest.nil?

        facts = record_of(latest).facts
        return NotDeployed.new(fleet: fleet) unless Inventory.carried_by?(facts)

        Deployed.new(inventory: Inventory.from_facts(facts))
      rescue Inventory::MalformedFactsError, Lifecycle::DeploymentRecord::MalformedPayloadError => e
        raise MalformedRecordError, "the latest deploy of #{fleet} is not a record this dev can read: #{e.message}"
      end

      private

      # The records a path lists; nil when the forge has no such repo.
      #
      # @param path [String]
      # @return [Array<Hash>, nil]
      # @raise [ApiError]
      # @raise [MalformedRecordError]
      sig { params(path: String).returns(T.nilable(T::Array[T::Hash[String, T.untyped]])) }
      def list(path)
        answer = JSON.parse(@gh.capture(["api", path]))
        raise MalformedRecordError, "gh api #{path} answered with #{answer.class}, not a list" unless answer.is_a?(Array)

        answer.each do |entry|
          raise MalformedRecordError, "gh api #{path} listed #{entry.class}, not an object" unless entry.is_a?(Hash)
        end
      rescue Lifecycle::Gh::CommandFailedError => e
        return nil if e.message.match?(HTTP_NOT_FOUND)

        raise ApiError, "the fleet's deploy record could not be read: #{e.message}"
      rescue JSON::ParserError => e
        raise MalformedRecordError, "gh api #{path} answered with something other than JSON: #{e.message}"
      end

      # The record a forge deployment carries. Its state is not read — the
      # inventory is what the deploy put on the hosts, whether every host
      # applied it yet or not — so the record stands as pending.
      #
      # @param deployment [Hash] the forge's deployment object
      # @return [Lifecycle::DeploymentRecord]
      # @raise [Lifecycle::DeploymentRecord::MalformedPayloadError]
      sig { params(deployment: T::Hash[String, T.untyped]).returns(Lifecycle::DeploymentRecord) }
      def record_of(deployment)
        Lifecycle::DeploymentRecord.from_payload(
          deployment["payload"], channel: CHANNEL, ref: deployment["ref"].to_s, state: Lifecycle::DeploymentState::Pending, description: nil,
        )
      end
    end
  end
end
