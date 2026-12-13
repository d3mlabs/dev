# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"
require_relative "declaration"
require_relative "dependency"
require_relative "edge"
require_relative "package_address"
require_relative "package_version"
require_relative "requirement"

module Dev
  module Deps
    # A pin as it crosses a release boundary: what an upstream's archive
    # exports in its `release.json`, and what a consumer's gh row reads
    # back as an edge of the release (Declarations::Published).
    #
    # It names the package at the address the upstream read it from, the
    # version the upstream locked, and the targets (in dev's grammar) its
    # pin locks — empty for a universal artifact — so the consuming side
    # reads it without the upstream's target grammar. Nothing here names a
    # build.
    #
    # It carries the pin: its source, integrity and the integration's facts
    # (the pin's metadata, less what the consumer's own walk restates), so
    # the consumer mints it at that version without asking a universe that
    # may no longer offer it (a brew formula moved on). Three regimes
    # cross, each what `edge` lifts it into:
    #
    # - carried: version and facts — an exact ask, minted from the carried
    #   version, no universe asked;
    # - coordinate: version, no facts (written before exports carried the
    #   pin) — an exact ask, resolved against the universe as before;
    # - versionless: facts, no version (a cask, which Homebrew names no
    #   version for — the name is the whole coordinate) — any of its
    #   universe, the offline singleton.
    #
    # Lifecycle's release manifest (Manifest::Release) nests these under
    # each archive's `exports`, `carries` and `deps`; the wire form here
    # is the entry's.
    class PublishedPin
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The keys of the carried pin, beside the address, version and targets.
      SOURCE = "source"
      HASH = "hash"
      METADATA = "metadata"

      # @return [PackageAddress] where the upstream read the package
      sig { returns(PackageAddress) }
      attr_reader :address

      # @return [String, nil] the version the upstream locked; nil on a
      #   cask, which Homebrew names no version for — the name is the
      #   whole coordinate, and a consumer takes any
      sig { returns(T.nilable(String)) }
      attr_reader :version

      # @return [Array<String>] the targets the pin locks, in dev's grammar
      sig { returns(T::Array[String]) }
      attr_reader :targets

      # @return [String, nil] the service's exact reference for the
      #   version, as the upstream's pin holds it
      sig { returns(T.nilable(String)) }
      attr_reader :source

      # @return [String, nil] the pin's integrity digest, where it has
      #   one (the lock's `hash`; named as PackageVersion names it,
      #   clear of Object#hash)
      sig { returns(T.nilable(String)) }
      attr_reader :digest

      # @return [Hash, nil] the integration's facts about the pin; nil
      #   on a coordinate pin
      sig { returns(T.nilable(T::Hash[String, T.untyped])) }
      attr_reader :metadata

      # @param address [PackageAddress]
      # @param version [String, nil] nil on a cask alone
      # @param targets [Array<String>]
      # @param source [String, nil]
      # @param digest [String, nil]
      # @param metadata [Hash, nil] present on a carried pin, even empty
      sig do
        params(
          address: PackageAddress, version: T.nilable(String), targets: T::Array[String],
          source: T.nilable(String), digest: T.nilable(String), metadata: T.nilable(T::Hash[String, T.untyped]),
        ).void
      end
      def initialize(address:, version:, targets:, source: nil, digest: nil, metadata: nil)
        @address = address
        @version = version
        @targets = T.let(targets.freeze, T::Array[String])
        @source = source
        @digest = digest
        @metadata = T.let(metadata&.freeze, T.nilable(T::Hash[String, T.untyped]))
        freeze
      end

      # @return [Boolean] whether the pin crosses with its facts, so a
      #   consumer mints it without a universe
      sig { returns(T::Boolean) }
      def carried?
        !metadata.nil?
      end

      # The edge a consumer's walk follows: the package at its address, at
      # exactly the version the upstream locked — any, for a versionless
      # pin — and, where the pin carries its facts and names a version,
      # the version to mint it from without asking its universe.
      #
      # @return [Edge]
      sig { returns(Edge) }
      def edge
        declaration = Declaration.new(
          name: address.name,
          integration: address.integration,
          requirement: requirement,
          coordinate: address.coordinate,
        )
        Edge.new(declaration:, carried: carried_version)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [address, version, targets, source, digest, metadata]
      end

      # @return [Hash] the JSON shape: the address's members, `version`
      #   (absent on a cask) and `targets`, then the carried pin's
      #   `source`, `hash` and `metadata` — each only where the pin has one
      sig { returns(T::Hash[String, T.untyped]) }
      def to_json_hash
        carried = { SOURCE => source, HASH => digest, METADATA => metadata }.compact
        address.to_json_hash.merge({ "version" => version }.compact).merge("targets" => targets).merge(carried)
      end

      class << self
        extend T::Sig

        # @param hash [Hash] one entry as `to_json_hash` writes it
        # @return [PublishedPin]
        # @raise [KeyError, TypeError, ArgumentError] on a malformed
        #   shape — a version missing from any pin but a cask's
        sig { params(hash: T::Hash[String, T.untyped]).returns(PublishedPin) }
        def from_json_hash(hash)
          targets = hash.fetch("targets")
          raise TypeError, "targets: expected a list" unless targets.is_a?(Array)

          metadata = hash[METADATA]
          raise TypeError, "#{METADATA}: expected an object" unless metadata.nil? || metadata.is_a?(Hash)

          address = PackageAddress.from_json_hash(hash)
          version = address.integration == Dependency::CASK_INTEGRATION ? hash["version"]&.to_s : hash.fetch("version").to_s

          new(
            address:,
            version:,
            targets: targets.map(&:to_s),
            source: hash[SOURCE]&.to_s,
            digest: hash[HASH]&.to_s,
            metadata:,
          )
        end
      end

      private

      # @return [Requirement] what the consumer asks: the exact version,
      #   or any of a versionless pin (the only requirement CaskScheme admits)
      sig { returns(Requirement) }
      def requirement
        locked = version
        locked.nil? ? Requirement::Any.new : Requirement::Exact.new(version: locked)
      end

      # @return [PackageVersion, nil] the version to mint from; nil for a
      #   coordinate pin and for a versionless one, which resolve against
      #   their universes
      sig { returns(T.nilable(PackageVersion)) }
      def carried_version
        facts = metadata
        locked = version
        return nil if facts.nil? || locked.nil?

        PackageVersion.carried(version: locked, digest:, source:, metadata: facts)
      end
    end
  end
end
