# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "dev/deps/demand"
require "dev/deps/package_id"
require "dev/lifecycle/closure"
require "dev/lifecycle/target"
require "dev/lifecycle/target_declaration"
require "dev/lifecycle/target_pattern"
require_relative "placement"
require_relative "target_placement"

module Dev
  module Cli
    # What a target asks of the lock before a verb acts on it, read off the
    # project's bindings: the groups its dependency closure names
    # (Lifecycle::Closure — its own `deps:`, and along every edge the
    # dependency's `deps:` and `exports:`), the environment image its
    # bound placement puts the build in, demanded by identity since the
    # image's group is the lock's business, not the target's, and the
    # platforms the target and the targets it builds on are for — what a
    # pin's dependency targets in those groups are fetched for (a
    # `snappy-server-linux64` build wants `SML-server-linux64`). One
    # instance per run, built by the composition root over the manifest's
    # declarations and bindings; what `dev up --target X`, `dev deps
    # install --target X` and the working verbs (`build`, `run`, `package`)
    # resolve their target through.
    #
    # A project whose lock was unreadable has no closure and no placements
    # (the composition root leaves both unbound so `dev deps update` stays
    # reachable): a target named then is refused naming the remediation.
    class TargetDemand
      extend T::Sig

      # `--target` named on a project that declares no `targets:`.
      class NoTargetsError < ArgumentError; end

      # A target named while the graph it is demanded through is unbound
      # (the lock was unreadable at load).
      class UnresolvedGraphError < RuntimeError; end

      # @param declarations [Array<Lifecycle::TargetDeclaration>] the manifest's `targets:`
      # @param closure [Lifecycle::Closure, nil] the graph over them; nil when the lock was unreadable
      # @param placements [Hash{String => TargetPlacement}] where each declaration's builds run, by name
      sig do
        params(
          declarations: T::Array[Lifecycle::TargetDeclaration],
          closure: T.nilable(Lifecycle::Closure),
          placements: T::Hash[String, TargetPlacement],
        ).void
      end
      def initialize(declarations:, closure:, placements:)
        @declarations = declarations
        @closure = closure
        @placements = placements
      end

      # What one target demands: its closure's groups, when its build is
      # placed in an environment image that image's pin, and the platforms
      # of its own build and of every build it depends on — the groups
      # reached along an edge are consumed by the edge's target, so its
      # platform is what their dependency targets are fetched for.
      #
      # @param target [Lifecycle::Target]
      # @return [Deps::Demand]
      # @raise [UnresolvedGraphError]
      sig { params(target: Lifecycle::Target).returns(Deps::Demand) }
      def demand_of(target)
        closure = closure!
        platforms = [target, *closure.dependencies(target)].filter_map(&:platform)
        Deps::Demand.new(groups: closure.groups(target), pins: image_pins(target), platforms:)
      end

      # The union of what the targets the patterns admit demand: an
      # operator's `--target` words, each a pattern over the declarations
      # (`snappy-editor` admits every build of the declaration). With no
      # word the ask is the whole lock — no group or pin is demanded — and
      # the platforms are every declared target's: a pin's dependency
      # target some target builds for is fetched whether or not the target
      # was named.
      #
      # @param names [Array<String>] target patterns, as given
      # @return [Deps::Demand]
      # @raise [NoTargetsError] when the project declares no targets
      # @raise [UnresolvedGraphError]
      # @raise [Lifecycle::TargetPattern::UnknownTargetError, Lifecycle::TargetPattern::UnsupportedPlatformError,
      #   Lifecycle::TargetPattern::UnsupportedConfigError, Lifecycle::TargetPattern::TrailingSegmentError]
      sig { params(names: T::Array[String]).returns(Deps::Demand) }
      def demand_for(names)
        return Deps::Demand.new(platforms: @declarations.flat_map(&:platforms)) if names.empty?
        if @declarations.empty?
          raise NoTargetsError, "--target #{names.first}: this project declares no `targets:` for a target to be named from"
        end

        names.flat_map { |name| Lifecycle::TargetPattern.parse(name, @declarations).targets }
          .map { |target| demand_of(target) }
          .reduce(Deps::Demand::NONE, :|)
      end

      # The targets +target+ builds on directly, in `depends_on:` order.
      #
      # @param target [Lifecycle::Target]
      # @return [Array<Lifecycle::Target>]
      # @raise [UnresolvedGraphError]
      sig { params(target: Lifecycle::Target).returns(T::Array[Lifecycle::Target]) }
      def edges(target)
        closure!.edges(target)
      end

      private

      # @return [Lifecycle::Closure]
      # @raise [UnresolvedGraphError]
      sig { returns(Lifecycle::Closure) }
      def closure!
        @closure || raise(UnresolvedGraphError,
          "the targets' dependency graph is unbound: the lock could not be read against dev.yml — run `dev deps update`")
      end

      # The image pin a target's build runs in, when it does: the lock pins
      # the image under the block's group, which the target's closure need
      # not name, so the pin is demanded by identity.
      #
      # @param target [Lifecycle::Target]
      # @return [Array<Deps::PackageId>] one pin, or none for a host build
      sig { params(target: Lifecycle::Target).returns(T::Array[Deps::PackageId]) }
      def image_pins(target)
        placement = @placements.fetch(target.declaration.name).placement_for(target)
        return [] unless placement.is_a?(Placement::Image)

        [Deps::PackageId.new(integration: :image, name: placement.image.name)]
      end

      # No targets to name: the projectless tree's, and a project's that
      # declares none.
      NONE = T.let(new(declarations: [], closure: nil, placements: {}).freeze, TargetDemand)
    end
  end
end
