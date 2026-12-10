# typed: strict
# frozen_string_literal: true

require "dev/environment_ref"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # The edges of a declaration's targets on one platform: the five keys
    # of a `targets:` entry that may differ per platform — where the
    # targets run (`environment:`), the lock groups they consume
    # (`deps:`), the groups a consumer of their artifact inherits
    # (`exports:`), the targets they build on (`depends_on:`), and the
    # targets whose exports their shipment carries (`carries:`). The
    # flat form declares one set shared by every platform; the
    # `platforms:` map form declares one per platform block
    # (TargetDeclaration#edges_for).
    #
    # As declared, unresolved: the environment is a reference the
    # composition root binds against the lock, the groups are names the
    # lock admits, and the edges are names in the target grammar that
    # Closure resolves over every declaration. Settled: a key the
    # declaration left out has already been filled with its shape's
    # default by the declaration (flat form) or the dev.yml boundary (a
    # block) — a consumer never asks what absence meant.
    class TargetEdges < T::Struct
      extend T::Sig
      include Dev::ValueEquality::Derived

      # Where the targets run, as declared; nil leaves it to the project's
      # default, as a command's absent `environment:` does.
      const :environment, T.nilable(EnvironmentRef), default: nil
      # The lock groups the targets consume — what a verb installs before
      # acting on one.
      const :deps, T::Array[Symbol], default: []
      # The lock groups a consumer of the targets' artifact inherits, and
      # what a dependent target reaches along its `depends_on:` edge.
      const :exports, T::Array[Symbol], default: []
      # The targets these build on, as written: names in the target
      # grammar, each admitting one target.
      const :depends_on, T::Array[String], default: []
      # The targets whose exports these targets' shipment carries to the
      # tool's consumers without building on them — an integration's
      # tooling, admitted by use rather than by the edge (dev#916). Names
      # in the target grammar, each admitting one target.
      const :carries, T::Array[String], default: []

      # The edge lists by their dev.yml key, for a rule that spans them.
      #
      # @return [Hash{String => Array<Symbol>, Array<String>}] `deps`, `exports`, `depends_on`, `carries`
      sig { returns(T::Hash[String, T::Array[T.any(Symbol, String)]]) }
      def lists
        { "deps" => deps, "exports" => exports, "depends_on" => depends_on, "carries" => carries }
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [environment, deps, exports, depends_on, carries]
      end
    end
  end
end
