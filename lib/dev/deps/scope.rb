# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "../value_equality"

module Dev
  module Deps
    # The resolution context a declaration is scoped under: which group asked
    # for it, and where/when it installs. Rides the resolve walk parent ->
    # child as a single unit — a dep only needed in one group/host/env can't
    # need its transitive closure anywhere else — which is why these three
    # axes live together and platform does not (platforms union per package
    # across declaring groups instead of inheriting).
    #
    # host and env use nil as their all-encompassing empty form ("installs
    # everywhere"), matching the declaration axes in docs/dependencies.md,
    # "Scoping a declaration";
    # group always names one and defaults to ROOT_GROUP.
    class Scope
      extend T::Sig
      include Dev::ValueEquality::Derived

      # The root group: where an ungrouped declaration lands — the project's
      # own declarations, what every buildable target shares. Named for what
      # it is (a group of the project, not a target of it); `group :project
      # do … end` spells it out and merges with it.
      ROOT_GROUP = :project

      # The root group's name before it was `project`. A lock written then
      # says `group: app` on every root pin, and a manifest or an install
      # flag may still spell it; each is read as ROOT_GROUP (group_named)
      # until every adopter has re-locked, after which the former name is
      # refused (dev#778, step 3).
      ROOT_GROUP_FORMER_NAME = :app

      # @return [Symbol] the group the dep was declared in (:project, :test, :build, …)
      sig { returns(Symbol) }
      attr_reader :group

      # @return [Symbol, nil] host OS the dep installs on (:darwin / :linux);
      #   nil means all hosts
      sig { returns(T.nilable(Symbol)) }
      attr_reader :host

      # @return [String, nil] execution context the dep is for ("ci" / "dev");
      #   nil means all envs
      sig { returns(T.nilable(String)) }
      attr_reader :env

      # @param group [Symbol] the group; defaults to ROOT_GROUP
      # @param host [Symbol, String, nil] host OS, coerced to a Symbol
      # @param env [String, Symbol, nil] environment name, coerced to a String
      sig do
        params(
          group: Symbol,
          host: T.nilable(T.any(Symbol, String)),
          env: T.nilable(T.any(String, Symbol)),
        ).void
      end
      def initialize(group: ROOT_GROUP, host: nil, env: nil)
        @group = group
        @host = T.let(host&.to_sym, T.nilable(Symbol))
        @env = T.let(env&.to_s, T.nilable(String))
        freeze
      end

      class << self
        extend T::Sig

        # The group a name means, wherever one is spelled — a lock pin's
        # `group:`, a manifest's `group :name do`, a `--group`/`--except`
        # flag: the root group under its former name, any other name itself.
        #
        # @param name [Symbol] a group as named
        # @return [Symbol]
        sig { params(name: Symbol).returns(Symbol) }
        def group_named(name)
          name == ROOT_GROUP_FORMER_NAME ? ROOT_GROUP : name
        end
      end

      # The context this scope resolves under when reached beneath a parent
      # — the Resolver's walk from a using declaration into the needs its
      # integration's manifest exports. Purpose is the consumer's, so the
      # group is the parent's; on the host and env axes the result is what
      # both agree on: an axis one side leaves open takes the other's value,
      # and a value both state must match. nil when they disagree — no
      # machine satisfies both, so a need scoped this way is simply not
      # needed beneath that parent (a darwin-only tool under a linux-only
      # use). A scope with nothing pinned narrows nothing: the parent's
      # context is inherited wholesale.
      #
      # @param parent [Scope] the declaring parent's context
      # @return [Scope, nil] the narrowed context, or nil when the two are
      #   disjoint on some axis
      sig { params(parent: Scope).returns(T.nilable(Scope)) }
      def under(parent)
        return nil if disjoint?(host, parent.host) || disjoint?(env, parent.env)

        Scope.new(group: parent.group, host: host || parent.host, env: env || parent.env)
      end

      # Install-scoping projection stamped onto minted pins, so host/env land
      # in the lockfile and the installer can filter on them. group is not
      # projected — it is a first-class Dependency field.
      #
      # @return [Hash{String => String}] host/env keys, present only when pinned
      sig { returns(T::Hash[String, String]) }
      def to_metadata
        meta = T.let({}, T::Hash[String, String])
        h = host
        e = env
        meta["host"] = h.to_s if h
        meta["env"] = e if e
        meta
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [group, host, env]
      end

      private

      # Two values of one axis disagree only when both are stated and differ;
      # an open side (nil) agrees with anything.
      #
      # @param mine [Symbol, String, nil] this scope's value
      # @param theirs [Symbol, String, nil] the other scope's value
      # @return [Boolean]
      sig do
        params(
          mine: T.nilable(T.any(Symbol, String)),
          theirs: T.nilable(T.any(Symbol, String)),
        ).returns(T::Boolean)
      end
      def disjoint?(mine, theirs)
        !mine.nil? && !theirs.nil? && mine != theirs
      end
    end
  end
end
