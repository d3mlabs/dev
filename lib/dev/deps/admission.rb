# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"
require_relative "package_id"

module Dev
  module Deps
    # Why a pin no manifest row names is in the lock. A row's own pin has
    # no admission — the row is reason enough; every other pin holds one
    # or more, each the thing that asked for it:
    #
    # - ByNeed(integration): an integration's own manifest needs the pin
    #   (the xcodes formula under xcode). Written by the Resolver's needs
    #   walk; read by the Installer as the edge it orders batches by, and
    #   by the merge as what still asks for the pin.
    # - ByEdge(admitter): a package's declared edges admitted the pin — a
    #   dev-released upstream's export, a mod's dependency. Written by the
    #   Resolver's walk; read by the merge as what still asks for the pin,
    #   and as what re-resolving the admitter may take away again.
    #
    # The lock spells them as the pin's `needed_by` (integration names) and
    # `admitted_by` (`<integration>:<name>`, as PackageId writes it) lines;
    # `serialize` and `deserialize` are the only readers and writers of
    # that spelling.
    module Admission
      extend T::Sig
      extend T::Helpers

      # Every includer is an Object; this tells Sorbet the Object protocol
      # exists on a value typed as the interface.
      include Kernel
      include Comparable

      abstract!
      sealed!

      # The lock's key for the integrations whose manifests need a pin.
      NEEDED_BY = "needed_by"

      # The lock's key for the packages whose declared edges admitted a pin.
      ADMITTED_BY = "admitted_by"

      # The lock's keys, together: what a pin's value hash holds beside its
      # attributes and metadata.
      KEYS = T.let([NEEDED_BY, ADMITTED_BY].freeze, T::Array[String])

      class << self
        extend T::Sig

        # The lock's spelling of a pin's admissions: the needs' integrations
        # under `needed_by`, the admitters under `admitted_by`, each sorted,
        # each key only when non-empty.
        #
        # @param admissions [Enumerable<Admission>]
        # @return [Hash{String => Array<String>}]
        sig { params(admissions: T::Enumerable[Admission]).returns(T::Hash[String, T::Array[String]]) }
        def serialize(admissions)
          needs = admissions.grep(ByNeed).map { |need| need.integration.to_s }.uniq.sort
          edges = admissions.grep(ByEdge).map { |edge| edge.admitter.to_s }.uniq.sort
          serialized = {}
          serialized[NEEDED_BY] = needs unless needs.empty?
          serialized[ADMITTED_BY] = edges unless edges.empty?
          serialized
        end

        # The admissions a lock entry's `needed_by` and `admitted_by` lines
        # name, in the lock's order; none for an entry without them.
        #
        # @param hash [Hash{String => Object}] a pin's value hash
        # @return [Array<Admission>]
        # @raise [PackageId::MalformedIdError] for an `admitted_by` entry that is not `<integration>:<name>`
        sig { params(hash: T::Hash[String, T.untyped]).returns(T::Array[Admission]) }
        def deserialize(hash)
          needs = Array(hash[NEEDED_BY]).map { |integration| ByNeed.new(integration: integration.to_s.to_sym) }
          edges = Array(hash[ADMITTED_BY]).map { |text| ByEdge.new(admitter: PackageId.parse(text.to_s)) }
          needs + edges
        end
      end

      # The order admissions list in: the needs, then the edges, each by
      # what admitted the pin — so a pin's list reads the same whichever
      # order the walk reached its admitters in.
      #
      # @param other [Admission]
      # @return [Integer]
      sig { params(other: Admission).returns(Integer) }
      def <=>(other)
        T.cast(rank <=> other.rank, Integer)
      end

      # @return [Array] what this admission sorts by: its kind, then its spelling
      sig { abstract.returns([Integer, String]) }
      def rank; end

      # An integration's own manifest needs the pin.
      class ByNeed
        extend T::Sig
        extend T::Helpers
        include Admission
        final!
        include Dev::ValueEquality::Derived

        # @return [Symbol] the integration whose manifest needs the pin
        sig(:final) { returns(Symbol) }
        attr_reader :integration

        # @param integration [Symbol]
        sig(:final) { params(integration: Symbol).void }
        def initialize(integration:)
          @integration = integration
          freeze
        end

        sig(:final) { override.returns([Integer, String]) }
        def rank
          [0, @integration.to_s]
        end

        # @return [Array] the members that constitute identity
        sig(:final) { override.returns(T::Array[T.anything]) }
        def equality_members
          [@integration]
        end
      end

      # A package's declared edges admitted the pin.
      class ByEdge
        extend T::Sig
        extend T::Helpers
        include Admission
        final!
        include Dev::ValueEquality::Derived

        # @return [PackageId] the package whose edges admitted the pin
        sig(:final) { returns(PackageId) }
        attr_reader :admitter

        # @param admitter [PackageId]
        sig(:final) { params(admitter: PackageId).void }
        def initialize(admitter:)
          @admitter = admitter
          freeze
        end

        sig(:final) { override.returns([Integer, String]) }
        def rank
          [1, @admitter.to_s]
        end

        # @return [Array] the members that constitute identity
        sig(:final) { override.returns(T::Array[T.anything]) }
        def equality_members
          [@admitter]
        end
      end
    end
  end
end
