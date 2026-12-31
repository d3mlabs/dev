# typed: strict
# frozen_string_literal: true

require_relative "build_id"
require_relative "deployment_state"
require_relative "shipment"
require_relative "track"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # What dev records of one deploy: the channel (the GitHub Deployment's
    # environment), the ref it was made from (the commit a store artifact
    # was packaged from, or the release's tag), the track, the builds that
    # shipped with their ids, and how it ended: the state and, in the
    # status's description, the publisher's Receipt or the failure's
    # message. This record on the forge is a deploy's only trace.
    #
    # The receipt's **facts** (Receipt#facts) ride in the payload beside
    # the builds, under `receipt`: what the publisher reads back of the
    # deploy later (Publisher#status) — the status's description is one
    # line for a person, and GitHub cuts it short. A record from before
    # facts were kept, or of a publisher that keeps none, has none.
    #
    # A build is carried by name, not as a Target: the ledger outlives the
    # declarations, so reading a record never needs the project's targets.
    class DeploymentRecord < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      # An artifact packaged outside a checkout carries no commit, so there
      # is nothing on the forge to record its deploy against.
      class UnknownRefError < RuntimeError; end

      # A payload read back from the forge that is not a record dev wrote:
      # a missing key, a word outside the vocabulary.
      class MalformedPayloadError < RuntimeError; end

      # The payload's shape version; bumped when a reader of today's shape
      # could not read tomorrow's.
      SCHEMA = 1
      # The payload key the receipt's facts sit under; absent when there are none.
      FACTS_KEY = "receipt"

      JsonHash = T.type_alias { T::Hash[String, T.untyped] }

      # One build the deploy shipped, with the id it was packaged under.
      class DeployedBuild < T::Struct
        extend T::Sig
        include Dev::ValueEquality::Derived

        const :name, String
        const :build_id, BuildId

        # @return [Hash] the JSON shape
        sig { returns(JsonHash) }
        def to_json_hash
          { "build" => name, "build_id" => build_id.to_s }
        end

        sig { returns(String) }
        def to_s
          "#{name} (#{build_id})"
        end
        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [name, build_id]
        end
      end

      const :channel, String
      const :ref, String
      const :track, Track
      # In accept order.
      const :builds, T::Array[DeployedBuild]
      const :state, DeploymentState
      # The receipt's summary on success, the failure's message otherwise;
      # nil when the status said nothing.
      const :description, T.nilable(String)
      # The receipt's facts; empty when the publisher kept none.
      const :facts, JsonHash, default: {}

      class << self
        extend T::Sig

        # The records one deploy of these archives makes: one per ref they
        # came from. One in the common case; more only when `--allow-stale`
        # shipped artifacts of different commits together, since a GitHub
        # Deployment is one (environment, ref).
        #
        # @param shipments [Array<Shipment>] what shipped, in accept order
        # @param channel [String] the channel's name
        # @param track [Track]
        # @param state [DeploymentState]
        # @param description [String, nil]
        # @param facts [Hash{String => Object}] the receipt's facts
        # @return [Array<DeploymentRecord>] in order of first appearance
        # @raise [UnknownRefError]
        sig do
          params(
            shipments: T::Array[Shipment],
            channel: String,
            track: Track,
            state: DeploymentState,
            description: T.nilable(String),
            facts: JsonHash,
          ).returns(T::Array[DeploymentRecord])
        end
        def of(shipments, channel:, track:, state:, description:, facts: {})
          shipments.group_by { |shipment| ref_of(shipment) }.map do |ref, shipped|
            new(
              channel:,
              ref:,
              track:,
              builds: shipped.map { |shipment| DeployedBuild.new(name: shipment.name, build_id: shipment.build_id) },
              state:,
              description:,
              facts:,
            )
          end
        end

        # A record read back from the forge: the deployment's own fields
        # plus the payload dev wrote and the latest status.
        #
        # @param payload [Object] the deployment's `payload` as the API returned it
        # @param channel [String] the deployment's environment
        # @param ref [String]
        # @param state [DeploymentState]
        # @param description [String, nil]
        # @return [DeploymentRecord]
        # @raise [MalformedPayloadError]
        sig do
          params(
            payload: T.untyped,
            channel: String,
            ref: String,
            state: DeploymentState,
            description: T.nilable(String),
          ).returns(DeploymentRecord)
        end
        def from_payload(payload, channel:, ref:, state:, description:)
          raise MalformedPayloadError, "deployment payload is not an object: #{payload.inspect}" unless payload.is_a?(Hash)

          builds = payload.fetch("builds")
          raise MalformedPayloadError, "deployment payload lists no builds" unless builds.is_a?(Array)

          facts = payload.fetch(FACTS_KEY, {})
          raise MalformedPayloadError, "deployment payload's #{FACTS_KEY} is not an object: #{facts.inspect}" unless facts.is_a?(Hash)

          new(
            channel:,
            ref:,
            track: Track.parse(payload.fetch("track").to_s),
            builds: builds.map do |entry|
              raise MalformedPayloadError, "deployment payload build is not an object: #{entry.inspect}" unless entry.is_a?(Hash)

              DeployedBuild.new(name: entry.fetch("build").to_s, build_id: BuildId.new(entry.fetch("build_id").to_s))
            end,
            state:,
            description:,
            facts: facts.transform_keys(&:to_s),
          )
        rescue KeyError, UnknownTrackError, BuildId::MalformedBuildIdError => e
          raise MalformedPayloadError, "deployment payload is not one dev wrote: #{e.message}"
        end

        private

        # @param shipment [Shipment]
        # @return [String] the commit it was packaged from, or its release's tag
        # @raise [UnknownRefError]
        sig { params(shipment: Shipment).returns(String) }
        def ref_of(shipment)
          shipment.ref ||
            raise(UnknownRefError, "#{shipment} was packaged outside a checkout: no commit to record its deploy against")
        end
      end

      # The deployment's payload: what dev wrote, read back by `status`.
      #
      # @return [Hash] the JSON shape
      sig { returns(JsonHash) }
      def payload
        base = { "schema" => SCHEMA, "track" => track.to_s, "builds" => builds.map(&:to_json_hash) }
        facts.empty? ? base : base.merge(FACTS_KEY => facts)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [channel, ref, track, builds, state, description, facts]
      end
    end
  end
end
