# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "declaration"
require_relative "dependency_target"
require_relative "package_address"
require_relative "package_id"
require_relative "requirement"
require_relative "scope"
require_relative "../value_equality"

module Dev
  module Deps
    # A Declaration married to the context it resolves under: fact-in-context.
    #
    # Project rows are born with explicit context (the DSL group's axes);
    # transitive declarations get the parent's Scope stamped by the Resolver
    # at walk time — context is a property of the path, which is why the bare
    # Declaration cannot carry it. Composition, deliberately not a subclass: a
    # ScopedDeclaration must never pass where a context-free Declaration is
    # expected (the facts side of the domain), and value equality across an
    # inheritance boundary is a trap.
    #
    # targets, platform, post_install, and materialization ride here rather
    # than in Scope because they are per-row and do not inherit: targets
    # union per package across the declaring rows (Resolver#declared_targets),
    # hooks run only for the row that declared them, and install
    # instructions describe how THIS project consumes the package. They also
    # cannot live on Declaration: the atom is shared with repository-reported
    # manifest edges, and no upstream manifest states where you install
    # something.
    class ScopedDeclaration
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [Declaration] the ask: name + integration + requirement + coordinate
      sig { returns(Declaration) }
      attr_reader :declaration

      # @return [Scope] the context the ask resolves under
      sig { returns(Scope) }
      attr_reader :scope

      # @return [String, nil] the group's `platform:`, in the publisher's
      #   spelling ("LinuxServer"); a knob dev#840 retires — the Resolver
      #   reads `targets` instead
      sig { returns(T.nilable(String)) }
      attr_reader :platform

      # @return [Array<DependencyTarget>] the published targets this row
      #   narrows the pin to (`targets: ["SML-server-linux64"]`); empty
      #   means every target the upstream publishes, as an unspecified
      #   `host:` means every host
      sig { returns(T::Array[DependencyTarget]) }
      attr_reader :targets

      # @return [Proc, Array<Proc>, nil] callable(s) run after the dep is
      #   fetched; never serialized to the lockfile
      sig { returns(T.nilable(T.any(Proc, T::Array[Proc]))) }
      attr_reader :post_install

      # @return [Hash{String => Object}] install instructions for this row
      #   (an asset glob, a build recipe); merged into the minted
      #   pin's metadata by the Resolver, never seen by a Repository. {} means
      #   the integration's tool owns layout.
      sig { returns(T::Hash[String, T.untyped]) }
      attr_reader :materialization

      # @param declaration [Declaration] the ask
      # @param scope [Scope] resolution context; defaults to the default scope
      # @param platform [String, nil] the group's platform, in the publisher's spelling
      # @param targets [Array<DependencyTarget>] the published targets to
      #   narrow to; defaults to [] (every published target)
      # @param post_install [Proc, Array<Proc>, nil] post-fetch hook(s)
      # @param materialization [Hash{String => Object}] install instructions;
      #   defaults to {} (tool-owned layout)
      sig do
        params(
          declaration: Declaration,
          scope: Scope,
          platform: T.nilable(String),
          targets: T::Array[DependencyTarget],
          post_install: T.nilable(T.any(Proc, T::Array[Proc])),
          materialization: T::Hash[String, T.untyped],
        ).void
      end
      def initialize(declaration:, scope: Scope.new, platform: nil, targets: [], post_install: nil, materialization: {})
        @declaration = declaration
        @scope = scope
        @platform = platform
        @targets = T.let(targets.dup.freeze, T::Array[DependencyTarget])
        @post_install = post_install
        @materialization = T.let(materialization.dup.freeze, T::Hash[String, T.untyped])
        freeze
      end

      # The same row under another context: what the Resolver's walk does to
      # a need an integration's manifest exports — the ask and the per-row
      # axes (platform, targets, hook, materialization) are the manifest's,
      # the context is the path's.
      #
      # @param scope [Scope] the context to resolve under
      # @return [ScopedDeclaration]
      sig { params(scope: Scope).returns(ScopedDeclaration) }
      def with_scope(scope)
        ScopedDeclaration.new(declaration:, scope:, platform:, targets:, post_install:, materialization:)
      end

      # @return [String] the ask's package name (delegated)
      sig { returns(String) }
      def name
        declaration.name
      end

      # @return [Symbol] the ask's integration (delegated)
      sig { returns(Symbol) }
      def integration
        declaration.integration
      end

      # @return [Requirement] the ask's requirement (delegated)
      sig { returns(Requirement) }
      def requirement
        declaration.requirement
      end

      # @return [Hash{String => Object}] the ask's integration options (delegated)
      sig { returns(T::Hash[String, T.untyped]) }
      def options
        declaration.options
      end

      # The package declared: its identity in its integration's universe.
      #
      # @return [PackageId]
      sig { returns(PackageId) }
      def id
        PackageId.new(integration:, name:)
      end

      # Where the package is read from: its identity at the coordinate the
      # declaration names — what the Resolver asks the
      # repository for.
      #
      # @return [PackageAddress]
      sig { returns(PackageAddress) }
      def address
        PackageAddress.new(integration:, name:, coordinate:)
      end

      # @return [Coordinate, nil] where the ask's universe lives (delegated)
      sig { returns(T.nilable(Coordinate)) }
      def coordinate
        declaration.coordinate
      end

      # @return [String, nil] the ask's addressable revision (delegated)
      sig { returns(T.nilable(String)) }
      def revision
        declaration.revision
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [declaration, scope, platform, targets, post_install, materialization]
      end
    end
  end
end
