# typed: strict
# frozen_string_literal: true

require "dev/deps/integration_kind"
require "dev/deps/scope"
require_relative "platform"
require_relative "target"
require_relative "target_declaration"
require_relative "target_edges"
require_relative "target_pattern"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # The project's dependency graph as its declarations state it — `deps:`,
    # `exports:`, `depends_on:` and `carries:` — resolved against the lock's groups and
    # the project's own targets, and the one place that derives from it what
    # a verb installs and builds before acting on a target:
    #
    #     groups(T)       = deps(T) ∪ ⋃ over D in dependencies(T): deps(D) ∪ exports(D)
    #     dependencies(T) = depends_on(T), transitively, a target before every target that builds on it
    #
    # A group named only in `exports:` enters a closure along an edge and
    # never otherwise; a declaration without edges has its own `deps` and
    # nothing to build first. Edges are declared per platform
    # (TargetDeclaration#edges_for — one set shared by every platform in
    # the flat form, one per block in the `platforms:` map form), so the
    # graph's nodes are a declaration's targets on one platform; the
    # config axis never enters, since configs multiply targets, not edges.
    # A `depends_on:` name is read from its node: a bare declaration name
    # is the same-platform target (`depends_on: [app]` from a win64 node
    # is `app-win64`), a qualified name is that target — of another
    # platform, a cross edge: a build-host tool the build runs. A group
    # enters the closure at the platform of the node that consumes it —
    # the target's own for its `deps`, the exporter's along an edge — and
    # that is the platform its pins are fetched for (#platforms_by_group).
    # The image a target runs in is not here: it is the target's
    # placement, bound beside this (Cli::PlacementBinder), and whether a
    # cross edge's dependency runs in it is checked against that placement
    # (Cli::CrossEdgeCheck).
    #
    # Built once at load and refused there: a group the lock does not
    # declare (the root and toolchain groups are always admitted — a
    # builder's default names them whether or not the lock pins anything
    # in them), an edge the grammar refuses or that admits several targets
    # (dev never picks between two values — a bare name with no
    # same-platform target among them), a cycle, and a closure whose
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

      # A `depends_on:` or `carries:` entry the target grammar refuses: no
      # declaration spells it, or an axis it names is not the declaration's.
      class InvalidDependencyError < ArgumentError; end

      # A `depends_on:` or `carries:` entry that leaves a declared axis open, admitting
      # several targets: a config left out, or a bare name read from a
      # node whose platform the dependency has no target on.
      class AmbiguousDependencyError < ArgumentError; end

      # `depends_on:` edges that lead back to where they started.
      class DependencyCycleError < ArgumentError; end

      # A target of a declaration this closure was not built over.
      class ForeignTargetError < ArgumentError; end

      # A closure holding pins that install under an interpreter — pip
      # under python, gems under ruby — with no group in it pinning that
      # interpreter.
      class MissingInterpreterError < ArgumentError; end

      # The groups every project may name whether or not its lock pins
      # anything in them: dev's own two names, which a builder's default
      # `deps` carries.
      NAMED_GROUPS = T.let([Deps::Scope::ROOT_GROUP, Deps::Scope::BUILD_GROUP].freeze, T::Array[Symbol])

      # A node of the graph: a declaration's targets on one platform (nil
      # for a platform-less declaration) — what one edge set belongs to.
      Node = T.type_alias { [TargetDeclaration, T.nilable(Platform)] }

      # @param declarations [Array<TargetDeclaration>] the project's, in declaration order
      # @param lock_groups [Hash{Symbol => Array<Symbol>}] the groups the lock pins anything in, each to the
      #   integrations of its pins (Deps::Lockfile#integrations_by_group)
      # @param kinds [Hash{Symbol => Deps::IntegrationKind}] integration → what its pins are
      #   (Deps::Registry.kinds): which install under an interpreter, and which one
      # @raise [UnknownGroupError]
      # @raise [InvalidDependencyError]
      # @raise [AmbiguousDependencyError]
      # @raise [DependencyCycleError]
      # @raise [MissingInterpreterError]
      sig do
        params(
          declarations: T::Array[TargetDeclaration],
          lock_groups: T::Hash[Symbol, T::Array[Symbol]],
          kinds: T::Hash[Symbol, Deps::IntegrationKind],
        ).void
      end
      def initialize(declarations:, lock_groups:, kinds:)
        @declarations = T.let(declarations.freeze, T::Array[TargetDeclaration])
        @lock_groups = T.let(lock_groups.freeze, T::Hash[Symbol, T::Array[Symbol]])
        @interpreter_of = T.let(interpreter_of(kinds).freeze, T::Hash[Symbol, Symbol])
        @admitted = T.let((NAMED_GROUPS + lock_groups.keys).uniq.freeze, T::Array[Symbol])
        @edges = T.let(resolve_edges("depends_on").freeze, T::Hash[TargetDeclaration, T::Hash[T.nilable(Platform), T::Array[Target]]])
        @carries = T.let(resolve_edges("carries").freeze, T::Hash[TargetDeclaration, T::Hash[T.nilable(Platform), T::Array[Target]]])
        validate_groups!
        validate_acyclic!
        validate_interpreters!
        freeze
      end

      # The groups whose pins install before a verb acts on +target+: its
      # platform's `deps`, then along every edge the dependency's `deps`
      # and `exports`, transitively. Each once, in first-reached order.
      #
      # @param target [Target] a target of one of the declarations
      # @return [Array<Symbol>]
      # @raise [ForeignTargetError]
      sig { params(target: Target).returns(T::Array[Symbol]) }
      def groups(target)
        groups_of(target.declaration, target.platform)
      end

      # The groups of #groups, each to the platforms its pins are fetched
      # for: the platform of the node that consumes it — +target+'s own
      # for its `deps`, and along an edge the dependency's, the exporter's,
      # since the stage reached along the edge was built there (a win64
      # build running the linux64 pak tool wants the tool's runtime pins
      # for linux64). A group reached from several nodes carries each
      # platform once; a platform-less node contributes none, so its
      # groups are fetched for what the installing side executes.
      #
      # @param target [Target] a target of one of the declarations
      # @return [Hash{Symbol => Array<Platform>}] in first-reached order
      # @raise [ForeignTargetError]
      sig { params(target: Target).returns(T::Hash[Symbol, T::Array[Platform]]) }
      def platforms_by_group(target)
        platforms_by_group_of(target.declaration, target.platform)
      end

      # The targets built before +target+: its platform's `depends_on`,
      # transitively, each once, in dependency order — a target before every
      # target that builds on it, so a verb builds them front to back.
      #
      # @param target [Target] a target of one of the declarations
      # @return [Array<Target>]
      # @raise [ForeignTargetError]
      sig { params(target: Target).returns(T::Array[Target]) }
      def dependencies(target)
        ordered = T.let([], T::Array[Target])
        collect(target.declaration, target.platform, ordered)
        ordered
      end

      # The groups a consumer of +target+'s artifact inherits across the
      # release boundary: its platform's `exports`, then those of every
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
        reached = dependencies(target).flat_map { |dependency| edge_set(dependency).exports }
        (edge_set(target).exports + reached).uniq
      end

      # The targets +target+ builds on directly: its platform's
      # `depends_on`, resolved, in declaration order. What a verb building
      # +target+ builds first, each by its own edges in turn.
      #
      # @param target [Target] a target of one of the declarations
      # @return [Array<Target>]
      # @raise [ForeignTargetError]
      sig { params(target: Target).returns(T::Array[Target]) }
      def edges(target)
        edges_of(target.declaration, target.platform)
      end

      # The targets whose exports +target+'s shipment carries: its
      # platform's `carries`, resolved, in declaration order. Not an edge:
      # nothing of them is built or installed for +target+, and nothing of
      # them enters its groups or its exports — a consumer of the shipment
      # admits what is carried by use, not by consuming the shipment
      # (dev#916).
      #
      # @param target [Target] a target of one of the declarations
      # @return [Array<Target>]
      # @raise [ForeignTargetError]
      sig { params(target: Target).returns(T::Array[Target]) }
      def carries(target)
        edges_of(target.declaration, target.platform) # the foreign-target refusal
        @carries.fetch(target.declaration).fetch(target.platform)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@declarations, @lock_groups]
      end

      private

      # The groups a declaration's targets on +platform+ install — the
      # closure is the node's: edges are declared per platform, so every
      # config of one has the same.
      #
      # @param declaration [TargetDeclaration]
      # @param platform [Platform, nil] nil for a platform-less declaration
      # @return [Array<Symbol>]
      # @raise [ForeignTargetError]
      sig { params(declaration: TargetDeclaration, platform: T.nilable(Platform)).returns(T::Array[Symbol]) }
      def groups_of(declaration, platform)
        platforms_by_group_of(declaration, platform).keys
      end

      # The groups a declaration's targets on +platform+ install, each to
      # the platforms of the nodes that consume it: the node's own `deps`
      # at +platform+, then along every edge the dependency's `deps` and
      # `exports` at the dependency's platform.
      #
      # @param declaration [TargetDeclaration]
      # @param platform [Platform, nil] nil for a platform-less declaration
      # @return [Hash{Symbol => Array<Platform>}] in first-reached order, each platform once
      # @raise [ForeignTargetError]
      sig { params(declaration: TargetDeclaration, platform: T.nilable(Platform)).returns(T::Hash[Symbol, T::Array[Platform]]) }
      def platforms_by_group_of(declaration, platform)
        ordered = T.let([], T::Array[Target])
        collect(declaration, platform, ordered)
        consumed = T.let([[declaration.edges_for(platform).deps, platform]], T::Array[[T::Array[Symbol], T.nilable(Platform)]])
        ordered.each do |dependency|
          set = edge_set(dependency)
          consumed << [set.deps + set.exports, dependency.platform]
        end
        by_group = T.let({}, T::Hash[Symbol, T::Array[Platform]])
        consumed.each do |groups, at|
          groups.each { |group| by_group[group] = (by_group.fetch(group, []) + [at].compact).uniq }
        end
        by_group
      end

      # @param target [Target]
      # @return [TargetEdges] the edges of the target's platform
      sig { params(target: Target).returns(TargetEdges) }
      def edge_set(target)
        target.declaration.edges_for(target.platform)
      end

      # Every node's entries under one target-naming key (`depends_on` or
      # `carries`), each resolved to the one target it names.
      #
      # @param key [String] the edge list's dev.yml key
      # @return [Hash{TargetDeclaration => Hash{Platform, nil => Array<Target>}}] in declaration order
      # @raise [InvalidDependencyError]
      # @raise [AmbiguousDependencyError]
      sig { params(key: String).returns(T::Hash[TargetDeclaration, T::Hash[T.nilable(Platform), T::Array[Target]]]) }
      def resolve_edges(key)
        @declarations.to_h do |declaration|
          per_platform = declaration.edges.to_h do |platform, set|
            names = T.cast(set.lists.fetch(key), T::Array[String])
            [platform, names.map { |name| resolve_edge(declaration, platform, key, name) }]
          end
          [declaration, per_platform]
        end
      end

      # One `depends_on:` or `carries:` entry read from its node: the
      # name's platform segment, when it omits one the dependency declares,
      # is the node's (TargetPattern#on_platform); the config segment is
      # never supplied, since configs multiply targets, not edges.
      #
      # @param declaration [TargetDeclaration] the declaration carrying the edge, for the message
      # @param platform [Platform, nil] the node's platform; nil for a platform-less declaration
      # @param key [String] the edge list's dev.yml key, for the message
      # @param name [String] the entry, as written
      # @return [Target]
      # @raise [InvalidDependencyError]
      # @raise [AmbiguousDependencyError]
      sig { params(declaration: TargetDeclaration, platform: T.nilable(Platform), key: String, name: String).returns(Target) }
      def resolve_edge(declaration, platform, key, name)
        pattern = TargetPattern.parse(name, @declarations).on_platform(platform)
        return pattern.target if pattern.fully_qualified?

        spanned = pattern.targets
        spanned_phrase = "#{spanned.size} #{spanned.one? ? "target" : "targets"} (#{spanned.map(&:name).join(", ")})"
        raise AmbiguousDependencyError,
          "#{subject(declaration, platform)}.#{key}: '#{name}' omits a declared axis: it is a pattern over " \
            "#{spanned_phrase} — name one fully#{same_platform_clause(declaration, platform, pattern)}"
      rescue TargetPattern::UnknownTargetError, TargetPattern::UnsupportedPlatformError,
             TargetPattern::UnsupportedConfigError, TargetPattern::TrailingSegmentError => e
        raise InvalidDependencyError, "#{subject(declaration, platform)}.#{key}: #{e.message}"
      end

      # Why a bare name stayed open on its platform axis, when that is
      # what it omits: the node has no platform to supply, or the
      # dependency has no target on it. Nothing when the open axis is the
      # config's, which a name always spells.
      #
      # @param declaration [TargetDeclaration] the declaration carrying the edge
      # @param platform [Platform, nil] the node's platform
      # @param pattern [TargetPattern] the entry, read from the node, still partial
      # @return [String] the clause after "name one fully", or ""
      sig { params(declaration: TargetDeclaration, platform: T.nilable(Platform), pattern: TargetPattern).returns(String) }
      def same_platform_clause(declaration, platform, pattern)
        return "" unless pattern.platform.nil? && pattern.declaration.platforms?

        lacking = platform ? "'#{pattern.declaration}' has no #{platform} target" : "'#{declaration}' has no platform"
        "; a bare name is the same-platform target, and #{lacking}"
      end

      # Walk the node's edges depth first, appending each dependency after
      # its own; terminates because the graph was proven acyclic.
      #
      # @param declaration [TargetDeclaration]
      # @param platform [Platform, nil]
      # @param ordered [Array<Target>] mutated: the dependencies so far
      # @return [void]
      # @raise [ForeignTargetError]
      sig { params(declaration: TargetDeclaration, platform: T.nilable(Platform), ordered: T::Array[Target]).void }
      def collect(declaration, platform, ordered)
        edges_of(declaration, platform).each do |dependency|
          next if ordered.include?(dependency)

          collect(dependency.declaration, dependency.platform, ordered)
          ordered << dependency
        end
      end

      # @param declaration [TargetDeclaration]
      # @param platform [Platform, nil]
      # @return [Array<Target>] the node's resolved edges
      # @raise [ForeignTargetError]
      sig { params(declaration: TargetDeclaration, platform: T.nilable(Platform)).returns(T::Array[Target]) }
      def edges_of(declaration, platform)
        per_platform = @edges.fetch(declaration) do
          raise ForeignTargetError,
            "target '#{declaration}' is not among the declarations this closure was built over " \
              "(#{@declarations.map(&:name).join(", ")})"
        end
        # A Target's platform is one of its declaration's, and the
        # declaration keyed one edge set per platform.
        per_platform.fetch(platform)
      end

      # @return [void]
      # @raise [UnknownGroupError]
      sig { void }
      def validate_groups!
        @declarations.each do |declaration|
          declaration.edges.each do |platform, set|
            { "deps" => set.deps, "exports" => set.exports }.each do |key, named|
              unknown = named - @admitted
              next if unknown.empty?

              raise UnknownGroupError,
                "#{subject(declaration, platform)}.#{key} names #{unknown.one? ? "group" : "groups"} " \
                  "#{unknown.map { |group| "'#{group}'" }.join(", ")}, which the lock does not declare " \
                  "(the groups are: #{@admitted.join(", ")}) — declare it in dependencies.rb and `dev deps update`, " \
                  "or name one of these"
            end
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
          declaration.edges.each_key do |platform|
            groups = groups_of(declaration, platform)
            kinds = groups.flat_map { |group| @lock_groups.fetch(group, []) }
            @interpreter_of.each do |tool, interpreter|
              next if !kinds.include?(tool) || kinds.include?(interpreter)

              tool_group = T.must(groups.find { |group| @lock_groups.fetch(group, []).include?(tool) })
              raise MissingInterpreterError,
                "#{subject(declaration, platform)} consumes group '#{tool_group}', whose #{tool} pins install under a " \
                  "`#{interpreter}` pin, and no group in its closure (#{groups.join(", ")}) pins one — " \
                  "#{interpreter_remedy(interpreter, tool_group)}"
            end
          end
        end
      end

      # The dev.yml path of a node's edges, for a message: the
      # declaration's when every platform shares them, the platform's
      # block otherwise.
      #
      # @param declaration [TargetDeclaration]
      # @param platform [Platform, nil]
      # @return [String] `targets.<name>` or `targets.<name>.platforms.<platform>`
      sig { params(declaration: TargetDeclaration, platform: T.nilable(Platform)).returns(String) }
      def subject(declaration, platform)
        return "targets.#{declaration}" if platform.nil? || declaration.shared_edges?

        "targets.#{declaration}.platforms.#{platform}"
      end

      # The tools that install under an interpreter, each to the
      # interpreter's integration — the kind table's UnderInterpreter rows.
      #
      # @param kinds [Hash{Symbol => Deps::IntegrationKind}]
      # @return [Hash{Symbol => Symbol}]
      sig { params(kinds: T::Hash[Symbol, Deps::IntegrationKind]).returns(T::Hash[Symbol, Symbol]) }
      def interpreter_of(kinds)
        kinds.each_with_object({}) do |(tool, kind), table|
          table[tool] = kind.interpreter if kind.is_a?(Deps::IntegrationKind::UnderInterpreter)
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

      # A depth-first walk over the nodes; an edge back into the path is a
      # cycle, reported as the path from where it closes.
      #
      # @return [void]
      # @raise [DependencyCycleError]
      sig { void }
      def validate_acyclic!
        state = T.let({}, T::Hash[Node, Symbol])
        @declarations.each do |declaration|
          declaration.edges.each_key { |platform| visit([declaration, platform], [], state) }
        end
      end

      # @param node [Node] the node being entered
      # @param path [Array<Node>] the nodes the walk is inside, root first
      # @param state [Hash{Node => Symbol}] mutated: `:visiting` while inside a node, `:done` after
      # @return [void]
      # @raise [DependencyCycleError]
      sig { params(node: Node, path: T::Array[Node], state: T::Hash[Node, Symbol]).void }
      def visit(node, path, state)
        case state[node]
        when :done then return
        when :visiting
          cycle = path.drop_while { |entry| entry != node } + [node]
          raise DependencyCycleError,
            "`depends_on:` forms a cycle: #{cycle.map { |entry| node_name(entry) }.join(" → ")} — " \
              "a target cannot build on one that builds on it"
        end

        state[node] = :visiting
        declaration, platform = node
        edges_of(declaration, platform).each do |dependency|
          visit([dependency.declaration, dependency.platform], path + [node], state)
        end
        state[node] = :done
      end

      # @param node [Node]
      # @return [String] the declaration's name with the platform segment, as a target spells it
      sig { params(node: Node).returns(String) }
      def node_name(node)
        declaration, platform = node
        [declaration.name, platform&.serialize].compact.join("-")
      end
    end
  end
end
