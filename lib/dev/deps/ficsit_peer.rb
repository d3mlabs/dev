# typed: strict
# frozen_string_literal: true

require "dev/lifecycle/manifest"
require_relative "../value_equality"
require_relative "requirement"

module Dev
  module Deps
    # A ficsit-published mod a plugin is built against: compiled against,
    # deployed beside, never bundled — the peer edge in the ficsit
    # integration's words. It is what a `.uplugin` `Plugins` reference
    # carrying a `SemVersion` says to SML's loader and to SMR, which reads
    # those references as the version's `dependencies` — the edges
    # FicsitRepository#find reports back as declarations.
    #
    # Derived from the pins a build exports (Manifest::Release::Export),
    # never written by hand: the pin the lock holds is the version the
    # plugin was compiled against, so the requirement is the caret range
    # over it — that version and every later one compatible with it under
    # semver, SML's own convention (`^3.12.0`). A descriptor disagreeing
    # with the lock would be a second source of truth.
    class FicsitPeer < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      # One mod exported at two versions. A lock holds one pin per mod, so
      # shipments disagreeing were not packaged under one lock.
      class ConflictingVersionsError < ArgumentError; end

      # The integration whose pins are peers: a ficsit mod requires ficsit
      # mods, and nothing else the mod manager could install beside it.
      INTEGRATION = :ficsit

      const :mod_reference, String
      # The caret range over the version the lock holds.
      const :requirement, Requirement::Caret

      class << self
        extend T::Sig

        # The peer an exported ficsit pin stands for.
        #
        # @param export [Lifecycle::Manifest::Release::Export] a ficsit pin an archive exports
        # @return [FicsitPeer]
        # @raise [Requirement::ParseError] a version SMR would not have published: not semver
        sig { params(export: Lifecycle::Manifest::Release::Export).returns(FicsitPeer) }
        def of_export(export)
          # A ficsit pin always locks a version: SMR publishes nothing without one.
          new(mod_reference: export.address.name, requirement: Requirement::Caret.new(version: T.must(export.version)))
        end

        # The peers among what a deploy's shipments export: the
        # ficsit-published pins, each mod once, in export order. Pins of
        # every other integration are not SMR's to install and stay out.
        #
        # @param exports [Array<Lifecycle::Manifest::Release::Export>] every shipment's, concatenated
        # @return [Array<FicsitPeer>]
        # @raise [ConflictingVersionsError]
        # @raise [Requirement::ParseError]
        sig { params(exports: T::Array[Lifecycle::Manifest::Release::Export]).returns(T::Array[FicsitPeer]) }
        def of_exports(exports)
          peers = exports.select { |export| export.address.integration == INTEGRATION }.map { |export| of_export(export) }.uniq
          conflicting = peers.group_by(&:mod_reference).values.find { |same_mod| same_mod.size > 1 }
          return peers if conflicting.nil?

          raise ConflictingVersionsError,
            "#{T.must(conflicting.first).mod_reference} is exported at #{conflicting.map { |peer| peer.requirement.version }.join(" and ")} — " \
              "the shipments were not packaged under one lock; `dev package` them again from this checkout"
        end
      end

      # @return [String] `<mod> <requirement>`, as the receipt names it
      sig { returns(String) }
      def to_s
        "#{mod_reference} #{requirement}"
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [mod_reference, requirement]
      end
    end
  end
end
