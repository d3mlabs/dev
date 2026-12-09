# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"
require_relative "environment"

module Dev
  module Deps
    # The resolution context a declaration is scoped under: which group asked
    # for it, and where/when it installs. Rides the resolve walk parent ->
    # child as a single unit — a dep only needed in one group/environment/
    # env can't need its transitive closure anywhere else — which is
    # why these axes live together and platform does not (platforms union
    # per package across declaring groups instead of inheriting).
    #
    # environment is the block the row is written in (Environment): an
    # `image` or `host` block of the manifest, nil for a row outside every
    # block — universal. environment and env use nil as their
    # all-encompassing empty form ("installs everywhere"), matching the
    # declaration axes in docs/dependencies.md, "Scoping a declaration";
    # group always names one and defaults to ROOT_GROUP.
    class Scope
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The root group: where an ungrouped declaration lands — the project's
      # own declarations, what every buildable target shares. Named for what
      # it is (a group of the project, not a target of it); `group :project
      # do … end` spells it out and merges with it.
      ROOT_GROUP = :project

      # The toolchain group (ADR-0011): what builds the project and ships
      # in no artifact — the one group a declaration consumes by default
      # beside the root when it has a `builder:` (Lifecycle::TargetDeclaration).
      BUILD_GROUP = :build

      # @return [Symbol] the group the dep was declared in (:project, :test, :build, …)
      sig { returns(Symbol) }
      attr_reader :group

      # @return [Environment, nil] the environment block the row is written
      #   in; nil for a universal row
      sig { returns(T.nilable(Environment)) }
      attr_reader :environment

      # @return [String, nil] execution context the dep is for ("ci" / "dev");
      #   nil means all envs
      sig { returns(T.nilable(String)) }
      attr_reader :env

      # @param group [Symbol] the group; defaults to ROOT_GROUP
      # @param environment [Environment, nil] the block the row is in; nil is universal
      # @param env [String, Symbol, nil] environment name, coerced to a String
      sig { params(group: Symbol, environment: T.nilable(Environment), env: T.nilable(T.any(String, Symbol))).void }
      def initialize(group: ROOT_GROUP, environment: nil, env: nil)
        @group = group
        @environment = environment
        @env = T.let(env&.to_s, T.nilable(String))
        freeze
      end

      # The context this scope resolves under when reached beneath a parent
      # — the Resolver's walk from a using declaration into the needs its
      # integration's manifest exports. Purpose is the consumer's, so the
      # group is the parent's; on the environment and env axes the result
      # is what both agree on: an axis one side leaves open takes the
      # other's value, and a value both state must match. nil when they
      # disagree — no machine satisfies both, so a need scoped this way is
      # simply not needed beneath that parent (a Mac host's row under an
      # image's). A scope with nothing pinned narrows nothing: the parent's
      # context is inherited wholesale.
      #
      # @param parent [Scope] the declaring parent's context
      # @return [Scope, nil] the narrowed context, or nil when the two are
      #   disjoint on some axis
      sig { params(parent: Scope).returns(T.nilable(Scope)) }
      def under(parent)
        return nil if disjoint?(environment, parent.environment) || disjoint?(env, parent.env)

        Scope.new(group: parent.group, environment: environment || parent.environment, env: env || parent.env)
      end

      # This scope with no environment: what a pin's own Scope reads as
      # (Dependency#scope), since a pin's environments are a set beside it.
      #
      # @return [Scope]
      sig { returns(Scope) }
      def universal
        Scope.new(group:, env:)
      end

      # Install-scoping projection stamped onto minted pins, so env lands
      # in the lockfile and the installer can filter on it. group is not
      # projected — it is a first-class Dependency field — and neither is
      # the environment: a pin's environments are the union over every row
      # that declares it, which the Resolver stamps (Environment::METADATA_KEY).
      #
      # @return [Hash{String => String}] the env key, present only when pinned
      sig { returns(T::Hash[String, String]) }
      def to_metadata
        e = env
        e ? { "env" => e } : {}
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [group, environment, env]
      end

      private

      # Two values of one axis disagree only when both are stated and differ;
      # an open side (nil) agrees with anything.
      #
      # @param mine [Symbol, String, Environment, nil] this scope's value
      # @param theirs [Symbol, String, Environment, nil] the other scope's value
      # @return [Boolean]
      sig do
        params(
          mine: T.nilable(T.any(Symbol, String, Environment)),
          theirs: T.nilable(T.any(Symbol, String, Environment)),
        ).returns(T::Boolean)
      end
      def disjoint?(mine, theirs)
        !mine.nil? && !theirs.nil? && mine != theirs
      end
    end
  end
end
