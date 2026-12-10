# typed: strict
# frozen_string_literal: true

require_relative "declaration"
require_relative "edge"
require_relative "../value_equality"

module Dev
  module Deps
    # A PackageVersion's claim about its declared dependencies — a sum type,
    # because a bare array cannot say which regime the claim was made under:
    # [] would collapse "this version affirmatively requires nothing" into
    # "the ecosystem's own tool owns a closure dev never sees".
    #
    # Exactly three variants, sealed so consumers can case-and-T.absurd:
    #
    # - Resolved(declarations): the repository reports the version's declared
    #   deps as facts dev can walk. Resolved([]) is the affirmative empty
    #   claim — including self-contained ecosystems (steam, gh artifacts)
    #   where the repository guarantees it by construction.
    # - Published(reader): the version publishes its declared deps beside
    #   its artifacts (a dev-released upstream's `release.json`), facts dev
    #   can walk but has not fetched: the listing that enumerated the
    #   universe did not carry them, and only the version the Resolver
    #   picks is walked, so the fetch waits for the pick. Each is an Edge:
    #   the ask, with the pin the upstream locked where its record carries
    #   one, minted from without a universe.
    # - ToolOwned: the ecosystem's tool (bundler, pip, luarocks, brew) owns
    #   transitive resolution; dev sees only the top-level asks.
    #
    # The claim travels with the data: each Repository constructs the variant
    # its regime warrants — construction is the dispatch, so no resolver
    # guard, registry attribute, or repository enum exists.
    #
    # See the transitive-dependency regimes table in docs/deps-architecture.md.
    class Declarations
      extend T::Sig
      extend T::Helpers
      abstract!
      sealed!

      # The declared deps are facts dev can walk.
      class Resolved < Declarations
        extend T::Sig
        include Dev::ValueEquality::Derived

        # @return [Array<Declaration>] the version's declared dependencies,
        #   normalized and integration-stamped by the reporting Repository
        sig { returns(T::Array[Declaration]) }
        attr_reader :declarations

        # @param declarations [Array<Declaration>] declared deps; [] is the
        #   affirmative "requires nothing"
        sig { params(declarations: T::Array[Declaration]).void }
        def initialize(declarations)
          @declarations = T.let(declarations.dup.freeze, T::Array[Declaration])
          freeze
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [declarations]
        end
      end

      # The declared deps are facts dev can walk, published beside the
      # version and read when it is picked. Two claims are the same when
      # they read through the same reader: what is read is not known until
      # it is.
      class Published < Declarations
        extend T::Sig
        include Dev::ValueEquality::Derived

        Reader = T.type_alias { T.proc.returns(T::Array[Edge]) }

        # @param reader [Proc] fetches and normalizes the version's declared
        #   deps, integration-stamped by the reporting Repository; raises the
        #   repository's own errors when the fetch fails
        sig { params(reader: Reader).void }
        def initialize(&reader)
          @reader = reader
          freeze
        end

        # @return [Array<Edge>] the version's declared dependencies, each
        #   with the pin it carries, if any
        sig { returns(T::Array[Edge]) }
        def read
          @reader.call
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          [@reader]
        end
      end

      # The ecosystem's tool owns transitive resolution; dev cannot see the
      # closure and must not pretend to.
      class ToolOwned < Declarations
        extend T::Sig
        include Dev::ValueEquality::Derived

        sig { void }
        def initialize
          freeze
        end

        # @return [Array] the members that constitute identity
        sig { override.returns(T::Array[T.anything]) }
        def equality_members
          []
        end
      end
    end
  end
end
