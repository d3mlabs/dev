# typed: strict
# frozen_string_literal: true

require "dev/deps/scope"
require_relative "target"
require_relative "target_declaration"
require_relative "target_pattern"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # The project's dependency graph as its declarations state it — `deps:`,
    # `exports:` and `depends_on:` — resolved against the lock's groups and
    # the project's own targets, and the one place that derives from it what
    # a verb installs and builds before acting on a target:
    #
    #     groups(T)       = deps(T) ∪ ⋃ over D in dependencies(T): deps(D) ∪ exports(D)
    #     dependencies(T) = depends_on(T), transitively, a target before every target that builds on it
    #
    # A group named only in `exports:` enters a closure along an edge and
    # never otherwise; a declaration without edges has its own `deps` and
    # nothing to build first. The image a target runs in is not here: it
    # is the target's placement, bound beside this (Cli::PlacementBinder).
    #
    # Built once at load and refused there: a group the lock does not
    # declare (the root and toolchain groups are always admitted — a
    # builder's default names them whether or not the lock pins anything
    # in them), an edge the grammar refuses or that admits several targets
    # (dev never picks between two values), a cycle, and a closure whose
    # tool pins want an interpreter no group in it pins — pip pins install
    # under a python, gems under a ruby, and a group is what it declares:
    # dev reaches into no other group for the interpreter. The first and
    # last read the lock, so they are the lock out of step with dev.yml
    # (dependencies.rb grew the group and the relock has not run yet): the
    # composition root reports them and leaves the graph unbound rather
    # than exit, so `dev deps update` stays served. The others are the
    # manifest's own faults and fail the load.
    class Closure
      extend T::Sig
      include Dev::ValueEquality::Derived

      # `deps:` or `exports:` names a group the lock pins nothing in.
      class UnknownGroupError < ArgumentError; end

      # A `depends_on:` entry the target grammar refuses: no declaration
      # spells it, or an axis it names is not the declaration's.
      class InvalidDependencyError < ArgumentError; end

      # A `depends_on:` entry that leaves a declared axis open, admitting
      # several targets.
      class AmbiguousDependencyError < ArgumentError; end

      # `depends_on:` edges that lead back to where they started.
      class DependencyCycleError < ArgumentError; end

      # A target of a declaration this closure was not built over.
      class ForeignTargetError < ArgumentError; end

      # A closure holding pins that install under an interpreter — pip
      # under python, gems under ruby — with no group in it pinning that
      # interpreter.
      class MissingInterpreterError < ArgumentError; end

      # The pins that install under an interpreter, to the interpreter's
      # integration.
      INTERPRETER_OF = T.let({ pip: :python, bundler: :ruby }.freeze, T::Hash[Symbol, Symbol])

      # The groups every project may name whether or not its lock pins
      # anything in them: dev's own two names, which a builder's default
      # `deps` carries.
      NAMED_GROUPS = T.let([Deps::Scope::ROOT_GROUP, Deps::Scope::BUILD_GROUP].freeze, T::Array[Symbol])

      # @param declarations [Array<TargetDeclaration>] the project's, in declaration order
      # @param lock_groups [Hash{Symbol => Array<Symbol>}] the groups the lock pins anything in, each to the
      #   integrations of its pins (Deps::Lockfile#integrations_by_group)
      # @raise [UnknownGroupError]
      # @raise [InvalidDependencyError]
      # @raise [AmbiguousDependencyError]
      # @raise [DependencyCycleError]
      # @raise [MissingInterpreterError]
      sig { params(declarations: T::Array[TargetDeclaration], lock_groups: T::Hash[Symbol, T::Array[Symbol]]).void }
      def initialize(declarations:, lock_groups:)
        @declarations = T.let(declarations.freeze, T::Array[TargetDeclaration])
        @lock_groups = T.let(lock_groups.freeze, T::Hash[Symbol, T::Array[Symbol]])
        @admitted = T.let((NAMED_GROUPS + lock_groups.keys).uniq.freeze, T::Array[Symbol])
        @edges = T.let(resolve_edges.freeze, T::Hash[TargetDeclaration, T::Array[Target]])
        validate_groups!
        validate_acyclic!
        validate_interpreters!
        freeze
      end

      # The groups whose pins install before a verb acts on +target+: its
      # declaration's `deps`, then along every edge the dependency's `deps`
      # and `exports`, transitively. Each once, in first-reached order.
      #
      # @param target [Target] a target of one of the declarations
      # @return [Array<Symbol>]
      # @raise [ForeignTargetError]
      sig { params(target: Target).returns(T::Array[Symbol]) }
      def groups(target)
        groups_of(target.declaration)
      end

      # The targets built before +target+: its declaration's `depends_on`,
      # transitively, each once, in dependency order — a target before every
      # target that builds on it, so a verb builds them front to back.
      #
      # @param target [Target] a target of one of the declarations
      # @return [Array<Target>]
      # @raise [ForeignTargetError]
      sig { params(target: Target).returns(T::Array[Target]) }
      def dependencies(target)
        ordered = T.let([], T::Array[Target])
        collect(target.declaration, ordered)
        ordered
      end

      # The groups a consumer of +target+'s artifact inherits across the
      # release boundary: its declaration's `exports`, then those of every
      # target it builds on — the artifact carries theirs, as a dependent
      # in this project gets them along the edge. Each once, in the order
      # of `dependencies`. Not its `deps`: nothing of +target+ is built on
      # the consuming side.
      #
      # @param target [Target] a target of one of the declarations
      # @return [Array<Symbol>]
      # @raise [ForeignTargetError]
      sig { params(target: Target).returns(T::Array[Symbol]) }
      def exports(target)
        reached = dependencies(target).flat_map { |dependency| dependency.declaration.exports }
        (target.declaration.exports + reached).uniq
      end

      # The targets +target+'s declaration builds on directly: its
      # `depends_on`, resolved, in declaration order. What a verb building
      # +target+ builds first, each by its own edges in turn.
      #
      # @param target [Target] a target of one of the declarations
      # @return [Array<Target>]
      # @raise [ForeignTargetError]
      sig { params(target: Target).returns(T::Array[Target]) }
      def edges(target)
        edges_of(target.declaration)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@declarations, @lock_groups]
      end

      private

      # The groups a declaration's targets install — the closure is the
      # declaration's: edges are declared per declaration, so every target
      # of one has the same.
      #
      # @param declaration [TargetDeclaration]
      # @return [Array<Symbol>]
      # @raise [ForeignTargetError]
      sig { params(declaration: TargetDeclaration).returns(T::Array[Symbol]) }
      def groups_of(declaration)
        ordered = T.let([], T::Array[Target])
        collect(declaration, ordered)
        reached = ordered.flat_map { |dependency| dependency.declaration.deps + dependency.declaration.exports }
        (declaration.deps + reached).uniq
      end

      # Every declaration's edges, each entry resolved to the one target it
      # names.
      #
      # @return [Hash{TargetDeclaration => Array<Target>}] in declaration order
      # @raise [InvalidDependencyError]
      # @raise [AmbiguousDependencyError]
      sig { returns(T::Hash[TargetDeclaration, T::Array[Target]]) }
      def resolve_edges
        @declarations.to_h do |declaration|
          [declaration, declaration.depends_on.map { |name| resolve_edge(declaration, name) }]
        end
      end

      # @param declaration [TargetDeclaration] the declaration carrying the edge, for the message
      # @param name [String] one `depends_on:` entry
      # @return [Target]
      # @raise [InvalidDependencyError]
      # @raise [AmbiguousDependencyError]
      sig { params(declaration: TargetDeclaration, name: String).returns(Target) }
      def resolve_edge(declaration, name)
        TargetPattern.parse(name, @declarations).target
      rescue TargetPattern::PartialPatternError => e
        raise AmbiguousDependencyError, "target '#{declaration}': `depends_on:` #{e.message}"
      rescue TargetPattern::UnknownTargetError, TargetPattern::UnsupportedPlatformError,
             TargetPattern::UnsupportedConfigError, TargetPattern::TrailingSegmentError => e
        raise InvalidDependencyError, "target '#{declaration}': `depends_on:` #{e.message}"
      end

      # Walk +declaration+'s edges depth first, appending each dependency
      # after its own; terminates because the graph was proven acyclic.
      #
      # @param declaration [TargetDeclaration]
      # @param ordered [Array<Target>] mutated: the dependencies so far
      # @return [void]
      # @raise [ForeignTargetError]
      sig { params(declaration: TargetDeclaration, ordered: T::Array[Target]).void }
      def collect(declaration, ordered)
        edges_of(declaration).each do |dependency|
          next if ordered.include?(dependency)

          collect(dependency.declaration, ordered)
          ordered << dependency
        end
      end

      # @param declaration [TargetDeclaration]
      # @return [Array<Target>] its resolved edges
      # @raise [ForeignTargetError]
      sig { params(declaration: TargetDeclaration).returns(T::Array[Target]) }
      def edges_of(declaration)
        @edges.fetch(declaration) do
          raise ForeignTargetError,
            "target '#{declaration}' is not among the declarations this closure was built over " \
              "(#{@declarations.map(&:name).join(", ")})"
        end
      end

      # @return [void]
      # @raise [UnknownGroupError]
      sig { void }
      def validate_groups!
        @declarations.each do |declaration|
          { "deps" => declaration.deps, "exports" => declaration.exports }.each do |key, named|
            unknown = named - @admitted
            next if unknown.empty?

            raise UnknownGroupError,
              "targets.#{declaration}.#{key} names #{unknown.one? ? "group" : "groups"} " \
                "#{unknown.map { |group| "'#{group}'" }.join(", ")}, which the lock does not declare " \
                "(the groups are: #{@admitted.join(", ")}) — declare it in dependencies.rb and `dev deps update`, " \
                "or name one of these"
          end
        end
      end

      # Every closure holding pins that install under an interpreter has a
      # group pinning that interpreter — the one the tools' own group
      # declares, one named beside it, or one reached along an edge.
      #
      # @return [void]
      # @raise [MissingInterpreterError]
      sig { void }
      def validate_interpreters!
        @declarations.each do |declaration|
          groups = groups_of(declaration)
          kinds = groups.flat_map { |group| @lock_groups.fetch(group, []) }
          INTERPRETER_OF.each do |tool, interpreter|
            next if !kinds.include?(tool) || kinds.include?(interpreter)

            tool_group = T.must(groups.find { |group| @lock_groups.fetch(group, []).include?(tool) })
            raise MissingInterpreterError,
              "targets.#{declaration} consumes group '#{tool_group}', whose #{tool} pins install under a `#{interpreter}` pin, " \
                "and no group in its closure (#{groups.join(", ")}) pins one — #{interpreter_remedy(interpreter, tool_group)}"
          end
        end
      end

      # @param interpreter [Symbol] the interpreter integration wanted
      # @param tool_group [Symbol] the group whose pins want it
      # @return [String] where the lock's interpreter is and the two fixes, or the declaration to add
      sig { params(interpreter: Symbol, tool_group: Symbol).returns(String) }
      def interpreter_remedy(interpreter, tool_group)
        home = @lock_groups.find { |_group, kinds| kinds.include?(interpreter) }&.first
        if home
          "the lock's #{interpreter} is in '#{home}': declare the #{interpreter} in '#{tool_group}', or add '#{home}' to `deps:`"
        else
          "the lock pins no #{interpreter}: declare `#{interpreter} \"<minor>\"` in '#{tool_group}' and `dev deps update`"
        end
      end

      # A depth-first walk over the declarations; an edge back into the
      # path is a cycle, reported as the path from where it closes.
      #
      # @return [void]
      # @raise [DependencyCycleError]
      sig { void }
      def validate_acyclic!
        state = T.let({}, T::Hash[TargetDeclaration, Symbol])
        @declarations.each { |declaration| visit(declaration, [], state) }
      end

      # @param declaration [TargetDeclaration] the node being entered
      # @param path [Array<TargetDeclaration>] the declarations the walk is inside, root first
      # @param state [Hash{TargetDeclaration => Symbol}] mutated: `:visiting` while inside a node, `:done` after
      # @return [void]
      # @raise [DependencyCycleError]
      sig { params(declaration: TargetDeclaration, path: T::Array[TargetDeclaration], state: T::Hash[TargetDeclaration, Symbol]).void }
      def visit(declaration, path, state)
        case state[declaration]
        when :done then return
        when :visiting
          cycle = path.drop_while { |node| node != declaration } + [declaration]
          raise DependencyCycleError,
            "`depends_on:` forms a cycle: #{cycle.map(&:name).join(" → ")} — a target cannot build on one that builds on it"
        end

        state[declaration] = :visiting
        edges_of(declaration).each { |dependency| visit(dependency.declaration, path + [declaration], state) }
        state[declaration] = :done
      end
    end
  end
end
