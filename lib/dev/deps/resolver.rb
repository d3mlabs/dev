# typed: strict
# frozen_string_literal: true

require_relative "selection_rule"
require_relative "declaration"
require_relative "declarations"
require_relative "dependency"
require_relative "dependency_target"
require_relative "environment"
require_relative "package"
require_relative "scoped_declaration"
require_relative "package_address"
require_relative "package_id"
require_relative "package_version"
require_relative "repository"
require_relative "requirement"
require_relative "scope"
require_relative "version_scheme"

module Dev
  module Deps
    # Resolves all dependency declarations into a flat list of pinned
    # Dependencies.
    #
    # The choice layer of the deps pipeline: repositories report facts (which
    # versions exist — Repository#find), schemes evaluate predicates (does a
    # version satisfy a requirement — VersionScheme), and this class chooses:
    # for each declaration it filters the package's universe through the
    # integration's scheme, takes the highest satisfying version the
    # universe's series heads admit (#choose: a range resolves among
    # deployed releases, an exact ask names its release), mints the pin,
    # and walks that version's edges to resolve transitives. Whole-set
    # solves (bundle lock) happen before resolution, in the integration's
    # Locker — by the time find runs, a tool-locked universe is already
    # materialized.
    #
    # Edges come from two places and ride one walk. A chosen version's
    # Resolved declarations claim is the universe's edge (a ficsit mod needs
    # a mod; a dev-released upstream's exported pins, Published and read on
    # the pick). The *needs table* is the integration's edge: the tooling
    # an integration shells to, as dev's own lock pins it (xcode needs the
    # `xcodes` formula; IntegrationNeeds), and every declaration of that
    # integration pulls those pins into the project's lock as they are —
    # minted from the carried pin, no universe asked — in the using
    # declaration's scope, with provenance (`needed_by`) the installer
    # orders by. See docs/deps-architecture.md.
    class Resolver
      extend T::Sig

      # A declaration names an integration the registry doesn't wire.
      class UnknownIntegrationError < StandardError; end

      # A declaration asks its channel something the channel cannot
      # evaluate: a form the channel's scheme does not support (a range over
      # a cask, over a Steam branch), a requirement against a channel with
      # no scheme at all (url, egs), or one the universe at hand cannot
      # answer (a range over a one-version brew family). The message names
      # the channel's reason and what it does take.
      class UnsupportedRequirementError < StandardError; end

      # The same package is declared twice with disagreeing asks. Carries
      # the package and the asks; the message names the package the way its
      # manifest line does (name, then channel).
      class ConflictingDeclarationError < StandardError
        extend T::Sig

        sig { returns(PackageId) }
        attr_reader :id

        sig { returns(T::Array[Ask]) }
        attr_reader :asks

        # @param id [PackageId] the package declared twice
        # @param asks [Array<Ask>] the disagreeing asks, in declaration order
        sig { params(id: PackageId, asks: T::Array[Ask]).void }
        def initialize(id:, asks:)
          @id = id
          @asks = asks
          super("#{id.name} (#{id.integration}) is declared with disagreeing asks: #{asks.map(&:inspect).join(" vs ")}")
        end
      end

      # No version in the package's universe satisfies the declaration —
      # requirement mismatch, missing requested platform, or empty universe.
      class NoSatisfyingVersionError < StandardError; end

      # The version chosen for one declaration and the rule that chose it.
      # An addressed declaration (a revision) has no rule: the author chose.
      class Pick < T::Struct
        const :version, PackageVersion
        const :rule, T.nilable(SelectionRule), default: nil
      end

      # What two declarations of one package must agree on to resolve once.
      Ask = T.type_alias { T::Hash[Symbol, T.untyped] }

      # The keys of a carried pin's metadata the project's own walk restates:
      # placement, provenance, the env axis.
      RESTATED_METADATA = T.let(
        [Environment::METADATA_KEY, Dependency::NEEDED_BY, "env"].freeze,
        T::Array[String],
      )

      # @param repositories [Hash{Symbol => Repository}] integration type → repository
      # @param schemes [Hash{Symbol => VersionScheme}] integration type → requirement semantics
      # @param needs [Hash{Symbol => Array<Dependency>}] integration type →
      #   the pins of its tooling, as dev's own lock carries them
      #   (IntegrationNeeds#table); absent means the integration needs no
      #   tooling of its own
      sig do
        params(
          repositories: T::Hash[Symbol, Repository],
          schemes: T::Hash[Symbol, VersionScheme],
          needs: T::Hash[Symbol, T::Array[Dependency]],
        ).void
      end
      def initialize(repositories:, schemes:, needs: {})
        @repositories = repositories
        @schemes = schemes
        @needs = needs
      end

      # Resolve all declarations into a flat list of pins, one per package
      # identity, in walk order. A declaration whose universe cannot be read
      # — a registry that refused the host's token, a network that is down —
      # is its repository's failure, and propagates: the Resolver chooses
      # among the versions that exist and has no policy for a universe it
      # cannot see.
      #
      # The resolved set is keyed by PackageId, so the same name under two
      # integrations is two packages — each resolves against its own
      # integration's universe. Transitive declarations resolve under the
      # integration their reporting Repository stamped on them (today always
      # its own).
      #
      # The needs of a declaration's integration ride the same walk, with the
      # integration as parent: each pin of its tooling is queued under the
      # using declaration's scope (narrowed by where dev's lock holds the
      # pin, if anywhere in particular), minted from the carried pin when
      # its turn comes, and records the integration under `needed_by`. A
      # project declaring the same tool itself takes over: its row resolves
      # as any other, and the pin keeps the provenance — the project locks
      # what it declares, dev what it does not.
      #
      # @param declarations [Array<ScopedDeclaration>] declared dependencies to resolve
      # @return [Array<Dependency>] one pin per package identity
      # @raise [ConflictingDeclarationError] if one package is declared with
      #   disagreeing asks
      # @raise [UnknownIntegrationError] if a declaration's integration has no repository
      # @raise [UnsupportedRequirementError] if a declaration's channel cannot evaluate its requirement
      # @raise [NoSatisfyingVersionError] if a declaration cannot be satisfied
      # @raise [StandardError] a repository's failure to read its universe
      sig { params(declarations: T::Array[ScopedDeclaration]).returns(T::Array[Dependency]) }
      def resolve(declarations)
        asks = reject_conflicts(declarations)

        targets = declared_targets(declarations)
        pins = T.let({}, T::Hash[PackageId, Dependency])
        chosen = T.let({}, T::Hash[PackageId, PackageVersion])
        needed_by = T.let({}, T::Hash[PackageId, T::Array[Symbol]])
        admitted_by = T.let({}, T::Hash[PackageId, T::Array[PackageId]])
        held = Holdings.new
        carried = T.let({}, T::Hash[PackageId, PackageVersion])
        queue = declarations.dup

        while (decl = queue.shift)
          id = decl.id
          widened = held.add(id, decl.scope.environment)
          if pins.key?(id)
            # Already pinned, reached again from another environment: its
            # closure is held there too, so the edges walk once more under
            # this scope. Nothing new to hold, nothing to walk.
            next unless widened

            queue.concat(universe_edges(chosen.fetch(id), decl, asks, carried, admitted_by))
            queue.concat(needs_under(decl, asks, needed_by, carried))
            next
          end

          named = targets[id] || []
          picked =
            if (version = carried[id]) then Pick.new(version:)
            elsif decl.revision then Pick.new(version: address(decl))
            else choose(decl, named)
            end
          pins[id] = mint(picked, decl, named)
          chosen[id] = picked.version
          queue.concat(universe_edges(picked.version, decl, asks, carried, admitted_by))
          queue.concat(needs_under(decl, asks, needed_by, carried))
        end

        stamp_provenance(stamp_environments(pins, held), needed_by, admitted_by)
      end

      # Bring the universes the declarations resolve against up to today,
      # where a universe is read through a local index (Repository#refresh!).
      #
      # @param declarations [Array<ScopedDeclaration>] the declarations about to resolve
      # @return [void]
      # @raise [Repository::RefreshError] if a refresh fails
      sig { params(declarations: T::Array[ScopedDeclaration]).void }
      def refresh!(declarations)
        declarations.filter_map { |decl| @repositories[decl.integration] }.uniq.each(&:refresh!)
      end

      private

      # The chosen version's declared deps as requirements under the parent's
      # context. Transitive deps inherit the declaring dep's Scope wholesale:
      # a dep only needed in one group/environment/env can't need its transitive
      # closure anywhere else. Each Declaration arrives finished from the
      # Repository (integration stamped, requirement normalized); only the
      # context is stamped here, because context is a property of the path,
      # not of the fact.
      #
      # A Published edge that carries its pin is minted from it when its
      # turn comes, the universe never asked — unless the project asked for
      # the package itself, in which case its own row resolves as any other
      # (the project locks what it declares; the upstream what it does not).
      #
      # Each edge's package is recorded as admitted by the declaration's —
      # recorded even when the package is already resolved, so the
      # provenance is complete whichever path reached it first: the merge
      # reads it as what still asks for a pin no row names.
      #
      # @param chosen [PackageVersion] the version just pinned
      # @param decl [ScopedDeclaration] the declaration it satisfies
      # @param asks [Hash{PackageId => Ask}] the project's asks, by package
      # @param carried [Hash{PackageId => PackageVersion}] the versions edges are minted from; grown here
      # @param admitted_by [Hash{PackageId => Array<PackageId>}] provenance under construction; grown here
      # @return [Array<ScopedDeclaration>] the edges to queue
      sig do
        params(
          chosen: PackageVersion,
          decl: ScopedDeclaration,
          asks: T::Hash[PackageId, Ask],
          carried: T::Hash[PackageId, PackageVersion],
          admitted_by: T::Hash[PackageId, T::Array[PackageId]],
        ).returns(T::Array[ScopedDeclaration])
      end
      def universe_edges(chosen, decl, asks, carried, admitted_by)
        edges =
          case (claim = chosen.declarations)
          when Declarations::Resolved
            claim.declarations.map { |edge| ScopedDeclaration.new(declaration: edge, scope: decl.scope) }
          when Declarations::Published
            # Fetched now, for the one version picked.
            claim.read.map do |edge|
              scoped = ScopedDeclaration.new(declaration: edge.declaration, scope: decl.scope)
              version = edge.carried
              carried[scoped.id] = version if version && !asks.key?(scoped.id)
              scoped
            end
          when Declarations::ToolOwned
            # The ecosystem's tool owns the closure; there is nothing to walk.
            []
          else
            T.absurd(claim)
          end
        edges.each { |edge| (admitted_by[edge.id] ||= []) << decl.id }
        edges
      end

      # The needs of the declaration's integration, as declarations under
      # the declaration's context: one per environment dev's lock holds the
      # pin in (one universal, for a pin held everywhere). A need held
      # nowhere the parent is placed applies nowhere beneath it and is
      # skipped (a darwin-only tool under a linux-only use). Each is
      # recorded as needed by this integration — recorded even when the
      # package is already resolved, so the provenance is complete
      # whichever path reached it first — and, unless the project asked
      # for the package itself, the version the pin is minted from is the
      # carried one.
      #
      # @param decl [ScopedDeclaration] the using declaration (the parent)
      # @param asks [Hash{PackageId => Ask}] the project's asks, by package
      # @param needed_by [Hash{PackageId => Array<Symbol>}] provenance under construction; grown here
      # @param carried [Hash{PackageId => PackageVersion}] the versions needs are minted from; grown here
      # @return [Array<ScopedDeclaration>] the needs to queue
      sig do
        params(
          decl: ScopedDeclaration,
          asks: T::Hash[PackageId, Ask],
          needed_by: T::Hash[PackageId, T::Array[Symbol]],
          carried: T::Hash[PackageId, PackageVersion],
        ).returns(T::Array[ScopedDeclaration])
      end
      def needs_under(decl, asks, needed_by, carried)
        @needs.fetch(decl.integration, []).flat_map do |pin|
          declaration = need_declaration(pin)
          id = pin.id
          scopes = need_scopes(pin).filter_map { |scope| scope.under(decl.scope) }
          next [] if scopes.empty?

          (needed_by[id] ||= []) << decl.integration
          carried[id] = carried_version(pin) unless asks.key?(id)
          scopes.map { |scope| ScopedDeclaration.new(declaration:, scope:) }
        end
      end

      # The ask a carried pin stands for: its package at its address, at
      # exactly its version.
      #
      # @param pin [Dependency] a pin of dev's lock
      # @return [Declaration]
      sig { params(pin: Dependency).returns(Declaration) }
      def need_declaration(pin)
        repository = @repositories[pin.integration]
        coordinate = repository&.address_of(pin)&.coordinate
        Declaration.new(
          name: pin.name,
          integration: pin.integration,
          requirement: Requirement::Exact.new(version: pin.version),
          coordinate:,
        )
      end

      # Where dev's lock holds the pin, as scopes a use narrows: one per
      # environment, or one universal scope.
      #
      # @param pin [Dependency]
      # @return [Array<Scope>]
      sig { params(pin: Dependency).returns(T::Array[Scope]) }
      def need_scopes(pin)
        environments = pin.environments
        return [Scope.new] if environments.nil?

        environments.sort_by(&:to_s).map { |environment| Scope.new(environment:) }
      end

      # The pin as a version to mint from: what dev locked — version, source,
      # integrity, the integration's facts — less what the project's own walk
      # restates: where it is held, who needs it, the group it was in.
      #
      # @param pin [Dependency]
      # @return [PackageVersion]
      sig { params(pin: Dependency).returns(PackageVersion) }
      def carried_version(pin)
        metadata = pin.metadata.reject { |key, _| RESTATED_METADATA.include?(key) }
        PackageVersion.carried(version: pin.version, digest: pin.hash, source: pin.source, metadata:)
      end

      # Where each package is held, as the walk learns it: every scope a
      # declaration of the package was reached under adds its environment,
      # and a universal one (no environment) makes the package universal
      # for good — a row outside every block is everywhere, whatever other
      # rows say. The same (integration, name) in several blocks is one pin
      # held in each (the one-pin rule); the rows' asks must already agree
      # (#reject_conflicts).
      class Holdings
        extend T::Sig

        sig { void }
        def initialize
          @environments = T.let({}, T::Hash[PackageId, T::Set[Environment]])
          @universal = T.let(Set.new, T::Set[PackageId])
        end

        # @param id [PackageId] the package
        # @param environment [Environment, nil] where this declaration of it is; nil is universal
        # @return [Boolean] whether the package is now held somewhere it was not
        sig { params(id: PackageId, environment: T.nilable(Environment)).returns(T::Boolean) }
        def add(id, environment)
          if environment.nil?
            return false if @universal.include?(id)

            @universal << id
            @environments.delete(id)
            return true
          end
          return false if @universal.include?(id)

          set = (@environments[id] ||= Set.new)
          set.add?(environment) ? true : false
        end

        # @param id [PackageId] the package
        # @return [Set<Environment>, nil] the environments holding it; nil when universal
        sig { params(id: PackageId).returns(T.nilable(T::Set[Environment])) }
        def of(id)
          return nil if @universal.include?(id)

          @environments[id]
        end
      end

      # Write each pin's environments: the set holding it, under
      # Environment::METADATA_KEY, in the lock's spelling; nothing for a
      # universal pin, so a lock of universal rows reads as it did before
      # placement was recorded.
      #
      # @param pins [Hash{PackageId => Dependency}] the walk's pins
      # @param held [Holdings] where each package is held
      # @return [Hash{PackageId => Dependency}] the pins, environments stamped
      sig { params(pins: T::Hash[PackageId, Dependency], held: Holdings).returns(T::Hash[PackageId, Dependency]) }
      def stamp_environments(pins, held)
        pins.to_h do |id, pin|
          environments = held.of(id)
          next [id, pin] if environments.nil? || environments.empty?

          [id, pin.with(metadata: pin.metadata.merge(Environment::METADATA_KEY => Environment.serialize(environments)))]
        end
      end

      # Write each pin's provenance: the integrations whose manifests need
      # the package, and the packages whose declared edges admitted it,
      # each sorted, so the lock reads the same whichever order the walk
      # ran.
      #
      # @param pins [Hash{PackageId => Dependency}] the walk's pins
      # @param needed_by [Hash{PackageId => Array<Symbol>}] provenance per package
      # @param admitted_by [Hash{PackageId => Array<PackageId>}] provenance per package
      # @return [Array<Dependency>] the pins, provenance stamped
      sig do
        params(
          pins: T::Hash[PackageId, Dependency],
          needed_by: T::Hash[PackageId, T::Array[Symbol]],
          admitted_by: T::Hash[PackageId, T::Array[PackageId]],
        ).returns(T::Array[Dependency])
      end
      def stamp_provenance(pins, needed_by, admitted_by)
        pins.map do |id, pin|
          provenance = {}
          provenance[Dependency::NEEDED_BY] = needed_by.fetch(id).map(&:to_s).uniq.sort if needed_by.key?(id)
          provenance[Dependency::ADMITTED_BY] = admitted_by.fetch(id).map(&:to_s).uniq.sort if admitted_by.key?(id)
          provenance.empty? ? pin : pin.with(metadata: pin.metadata.merge(provenance))
        end
      end

      # Lift an addressed ask. The author forewent resolution: no universe is
      # queried, no scheme runs — the repository lifts the revision into a
      # version (Repository#at is pure) and the pin is minted from it
      # directly. A repository with no continuous space refuses, and that
      # refusal propagates: an address into a space that doesn't exist is the
      # declaration being wrong.
      #
      # @param decl [ScopedDeclaration] a revision-pinned declaration
      # @return [PackageVersion] the lifted version
      # @raise [UnknownIntegrationError] if the integration has no repository
      # @raise [Repository::NoAddressableSpaceError] if the integration's
      #   universe has no continuous space
      sig { params(decl: ScopedDeclaration).returns(PackageVersion) }
      def address(decl)
        repository = @repositories[decl.integration]
        raise UnknownIntegrationError, "no repository registered for #{decl.integration.inspect}" unless repository

        repository.at(decl.address, T.must(decl.revision))
      end

      # Ask the declaration's repository for the package universe, keep the
      # versions that satisfy the requirement (per the integration's
      # scheme) and publish every target the rows name, and let the
      # SelectionRule choose among them: the greatest the universe's
      # series heads admit — a range resolves among deployed releases, an
      # exact ask names its release.
      #
      # The requirement is held to the scheme's contract first, before any
      # I/O: a form the channel does not support is the declaration being
      # wrong, and says so without a universe. Once the universe is read
      # the scheme gets a second say (VersionScheme#refusal) for a form it
      # supports in general but this universe cannot answer.
      #
      # The repository's query is the walk's one I/O, and its failure is the
      # one failure that is not a verdict on the declaration: the universe
      # may well hold a satisfying version this host cannot see. It
      # propagates as the repository raised it.
      #
      # @param decl [ScopedDeclaration] the declaration to satisfy
      # @param targets [Array<DependencyTarget>] union of the declaring
      #   rows' targets; empty means every target the version publishes
      # @return [Pick] the chosen version with the rule that chose it
      # @raise [UnknownIntegrationError] if the repository is unwired
      # @raise [UnsupportedRequirementError] if the channel cannot evaluate the requirement
      # @raise [NoSatisfyingVersionError] if nothing in the universe qualifies,
      #   or nothing the heads admit does
      sig do
        params(
          decl: ScopedDeclaration,
          targets: T::Array[DependencyTarget],
        ).returns(Pick)
      end
      def choose(decl, targets)
        repository = @repositories[decl.integration]
        raise UnknownIntegrationError, "no repository registered for #{decl.integration.inspect}" unless repository

        scheme = @schemes[decl.integration]
        reject_unsupported(decl, scheme)

        package = repository.find(decl.address)
        if scheme && (reason = scheme.refusal(name: decl.name, requirement: decl.requirement, versions: package.versions))
          raise UnsupportedRequirementError, reason
        end

        candidates = package.versions.select do |version|
          (scheme.nil? || satisfies?(scheme, version, decl.requirement)) &&
            unpublished_targets(version, targets).empty?
        end
        raise NoSatisfyingVersionError, no_satisfying_message(decl, package, targets, scheme) if candidates.empty?

        # A universe can list one version string several times (e.g. per-arch
        # rows); selection is over distinct version strings, first fact wins.
        by_version = T.let({}, T::Hash[String, PackageVersion])
        candidates.each { |version| by_version[version.version] ||= version }

        choice = SelectionRule.choose(requirement: decl.requirement, scheme:, heads: package.heads, candidates: by_version.values)
        Pick.new(version: choice.version, rule: choice.rule)
      rescue SelectionRule::NothingDeployedError => e
        raise NoSatisfyingVersionError, "#{decl.name} `#{decl.requirement}`: #{e.message}"
      end

      # Hold the declaration's ask to its channel's contract: a scheme-less
      # channel (url, egs, image — the address is the whole ask) takes
      # nothing but the empty ask and no options; a channel with a scheme
      # takes the forms its scheme supports.
      #
      # @param decl [ScopedDeclaration]
      # @param scheme [VersionScheme, nil] the integration's semantics, if any
      # @return [void]
      # @raise [UnsupportedRequirementError]
      sig { params(decl: ScopedDeclaration, scheme: T.nilable(VersionScheme)).void }
      def reject_unsupported(decl, scheme)
        if scheme.nil?
          return if decl.requirement.any? && decl.options.empty?

          asked = decl.requirement.any? ? decl.options.inspect : "`#{decl.requirement}`"
          raise UnsupportedRequirementError,
            "#{decl.name}: #{decl.integration} takes no requirement — its declaration is the whole address, " \
              "so there is nothing to select with #{asked}"
        end
        return if scheme.supports?(decl.requirement)

        raise UnsupportedRequirementError,
          "#{decl.name}: #{decl.integration} cannot evaluate `#{decl.requirement}` — it takes #{scheme.supported}"
      end

      # Requirement satisfaction, treating versions the scheme cannot parse
      # as non-satisfying: a universe can contain versions that predate or
      # ignore the ecosystem's conventions, and they simply aren't
      # candidates. A requirement the scheme cannot read, by contrast,
      # propagates — that's the user's declaration being wrong.
      #
      # @param scheme [VersionScheme] the integration's requirement semantics
      # @param version [PackageVersion] the candidate
      # @param requirement [Requirement] the declaration's requirement
      # @return [Boolean]
      sig do
        params(
          scheme: VersionScheme,
          version: PackageVersion,
          requirement: Requirement,
        ).returns(T::Boolean)
      end
      def satisfies?(scheme, version, requirement)
        scheme.satisfies?(version, requirement)
      rescue VersionScheme::InvalidVersionError
        false
      end

      # The named targets the version does not publish. A row that names
      # none asks for every published target, so nothing is missing; a row
      # that names one asks for bytes, and a version whose variants are not
      # dev targets at all (brew's bottle tags) publishes none of them.
      #
      # @param version [PackageVersion] the candidate
      # @param targets [Array<DependencyTarget>] the targets the rows name
      # @return [Array<DependencyTarget>] those the version has no artifact for
      sig { params(version: PackageVersion, targets: T::Array[DependencyTarget]).returns(T::Array[DependencyTarget]) }
      def unpublished_targets(version, targets)
        targets.reject { |target| version.targets.key?(target.name) }
      end

      # Mint the pin: the chosen version's facts become the Dependency, the
      # declaration contributes name/integration/group, its materialization
      # (install instructions the repository never saw), the post-install
      # hook, and the install-scoping axes; the rule that chose the version
      # rides along for the lock report. The version's source — the
      # service's exact reference for it — becomes the pin's `source`, and
      # the version digest becomes the pin's integrity hash uniformly; an empty version string (ecosystems
      # that expose no version — brew casks, url artifacts) becomes a nil pin
      # version, unless the author named a display label (a url tag:), which
      # is promoted out of the materialization into the version slot.
      # Versions carrying per-platform artifacts get them projected into
      # install facts, narrowed to the targets the rows name.
      #
      # @param picked [Pick] the version the resolver picked, and the rule that picked it
      # @param decl [ScopedDeclaration] the declaration it satisfies
      # @param targets [Array<DependencyTarget>] union of the declaring rows' targets
      # @return [Dependency]
      # @raise [NoSatisfyingVersionError] if an addressed version does not publish a named target
      sig do
        params(
          picked: Pick,
          decl: ScopedDeclaration,
          targets: T::Array[DependencyTarget],
        ).returns(Dependency)
      end
      def mint(picked, decl, targets)
        chosen = picked.version
        # Redundant after #choose, which admits no such candidate; an
        # addressed version (#address) met no filter, and the author's
        # address does not skip the row's targets.
        missing = unpublished_targets(chosen, targets)
        unless missing.empty?
          published = chosen.targets.empty? ? "no targets" : chosen.targets.keys.join(", ")
          raise NoSatisfyingVersionError,
            "#{decl.name} #{chosen.version} publishes no #{missing.join(", ")} (it publishes #{published})"
        end

        metadata = chosen.metadata.merge(decl.materialization)
        pin_version = chosen.version.empty? ? metadata.delete("version_label") : chosen.version
        hash = chosen.platforms.any? && chosen.artifacts.any? ? project_artifacts(metadata, chosen, targets) : chosen.digest

        dependency = Dependency.new(
          name: decl.name,
          integration: decl.integration,
          group: decl.scope.group,
          version: pin_version,
          hash: hash,
          source: chosen.source,
          metadata: metadata,
          rule: picked.rule,
        )
        attach_install_scoping(dependency, decl)
      end

      # Project the chosen version's per-platform artifacts (universe facts)
      # into the pin's install facts: a block of them, which is what its
      # integration installs from (dev#832). The block replaces the
      # single-target shape — no one variant is THE pin, so the pin's hash
      # is nil and each entry carries its own.
      #
      # The block is keyed as the version names its variants. A version
      # whose variants are dev targets (`PackageVersion#targets`: a ficsit
      # mod's `SML-win64`, `SML-server-linux64`) gets a `targets` block
      # keyed by those names, so the lock speaks dev's target grammar and
      # the publisher's spelling stays inside its integration; it covers
      # the targets the rows name, else every target the version publishes
      # — unspecified is universal, a `targets:` narrows (dev#838) — in the publisher's order either way. A target's entry
      # is identity and integrity, the hash alone: where the bytes are is
      # the integration's to ask its forge at install (dev#835), never a
      # URL the lock would carry past the forge's rotation of it. A version
      # whose variants are the publisher's own names (brew's bottle tags)
      # gets a `platforms` block keyed by those, covering every one — the
      # lock describes the universe, not the machine that wrote it, so a
      # brew formula's pin is the same whether a Mac or a Linux box ran
      # `dev deps update` — each entry with the bottle's URL beside its
      # hash: the tool fetches, dev records for audit.
      #
      # Lives here, not in a Repository: which targets a pin describes is a
      # property of the declarations meeting the version, and a repository
      # never sees declarations.
      #
      # @param metadata [Hash] the pin metadata under construction (mutated)
      # @param chosen [PackageVersion] the chosen version, publishing named platforms
      # @param targets [Array<DependencyTarget>] the targets the rows name,
      #   each published by the version; empty means every one
      # @return [nil] the pin's integrity hash: none, the block carries them
      sig do
        params(
          metadata: T::Hash[String, T.untyped],
          chosen: PackageVersion,
          targets: T::Array[DependencyTarget],
        ).returns(NilClass)
      end
      def project_artifacts(metadata, chosen, targets)
        if chosen.targets.any?
          named = targets.map(&:name)
          locked = named.empty? ? chosen.targets : chosen.targets.select { |target, _| named.include?(target) }
          metadata[Dependency::TARGETS] = locked.transform_values { |platform| { "hash" => chosen.artifacts.fetch(platform).digest } }
        else
          metadata["platforms"] = chosen.artifacts.select { |platform, _| chosen.platforms.include?(platform) }
            .transform_values { |artifact| { "hash" => artifact.digest, "link" => artifact.uri } }
        end
        nil
      end

      # Reject sets where one package is declared with disagreeing asks —
      # requirement, options, coordinate, revision, or materialization. A dep declared in several
      # groups resolves once, so agreement is the precondition for that single
      # resolution being right for everyone; disagreeing asset globs would
      # otherwise let one row's materialization win silently. Grouping is per
      # (integration, name): the same name under two integrations is two
      # packages, free to carry different asks. (Targets, group, environment
      # and env may differ — they are axes, not asks.)
      #
      # @param declarations [Array<ScopedDeclaration>]
      # @return [Hash{PackageId => Ask}] the one ask per package,
      #   for the walk to hold later asks (an integration's needs) to
      # @raise [ConflictingDeclarationError]
      sig { params(declarations: T::Array[ScopedDeclaration]).returns(T::Hash[PackageId, Ask]) }
      def reject_conflicts(declarations)
        declarations.group_by(&:id).to_h do |id, decls|
          asks = decls.map { |d| ask(d) }.uniq
          raise ConflictingDeclarationError.new(id:, asks:) if asks.size > 1

          [id, T.must(asks.first)]
        end
      end

      # What a declaration asks for — everything two declarations of one
      # package must agree on to resolve once.
      #
      # @param decl [ScopedDeclaration]
      # @return [Ask]
      sig { params(decl: ScopedDeclaration).returns(Ask) }
      def ask(decl)
        {
          requirement: decl.requirement,
          options: decl.options,
          coordinate: decl.coordinate,
          revision: decl.revision,
          materialization: decl.materialization,
        }
      end

      # Stamp the declaration's install-scoping axis (env) onto the resolved
      # dependency's metadata so it serializes into the lockfile and the
      # installer can filter on it. Done here, uniformly, so no
      # repository has to know these axes exist — a repository resolves what a
      # dep IS; where it installs is resolver/installer plumbing. The
      # environment axis is stamped once the walk is complete
      # (#stamp_environments): it is a union over rows, not one row's.
      #
      # @param dependency [Dependency] freshly minted
      # @param decl [ScopedDeclaration] the declaration it came from
      # @return [Dependency]
      sig { params(dependency: Dependency, decl: ScopedDeclaration).returns(Dependency) }
      def attach_install_scoping(dependency, decl)
        extra = decl.scope.to_metadata
        return dependency if extra.empty?

        dependency.with(metadata: dependency.metadata.merge(extra))
      end

      # Collect, per package (integration + name), the targets of every row
      # that declares it: the rows' union, so the same dep declared in two
      # groups resolves once for both — a row naming none widens the union
      # to every published target, since unspecified is universal. Scoped
      # per integration, so one ecosystem's targets never leak into
      # another's.
      #
      # @param declarations [Array<ScopedDeclaration>]
      # @return [Hash{PackageId => Array<DependencyTarget>}] package → the
      #   targets named for it, de-duped; empty when any row names none
      sig do
        params(
          declarations: T::Array[ScopedDeclaration],
        ).returns(T::Hash[PackageId, T::Array[DependencyTarget]])
      end
      def declared_targets(declarations)
        declarations.group_by(&:id).transform_values do |rows|
          rows.any? { |row| row.targets.empty? } ? [] : rows.flat_map(&:targets).uniq
        end
      end

      # A NoSatisfyingVersionError message that says why: what was asked,
      # what the universe held. When the requirement alone rules out every
      # version (not the target filter), the scheme gets first say
      # (VersionScheme#unsatisfied) — a fact-matching ecosystem can name
      # the fact that moved where a count cannot. When a named target is
      # what no version publishes, each version's targets are listed.
      #
      # @param decl [ScopedDeclaration]
      # @param package [Package]
      # @param targets [Array<DependencyTarget>] the targets the rows name
      # @param scheme [VersionScheme, nil] the integration's semantics, if any
      # @return [String]
      sig do
        params(
          decl: ScopedDeclaration,
          package: Package,
          targets: T::Array[DependencyTarget],
          scheme: T.nilable(VersionScheme),
        ).returns(String)
      end
      def no_satisfying_message(decl, package, targets, scheme)
        if scheme && package.versions.none? { |version| satisfies?(scheme, version, decl.requirement) }
          explained = scheme.unsatisfied(name: decl.name, requirement: decl.requirement, versions: package.versions)
          return explained if explained
        end

        wanted = decl.requirement.any? ? "any version" : "`#{decl.requirement}`"
        universe = "#{package.versions.size} version(s)"
        unless targets.empty?
          wanted += " publishing #{targets.join(", ")}"
          published = package.versions.map do |version|
            "#{version.version} publishes #{version.targets.empty? ? "no targets" : version.targets.keys.join(", ")}"
          end
          universe += "; #{published.join("; ")}"
        end
        "no version of #{decl.name} satisfies #{wanted} (universe: #{universe})"
      end
    end
  end
end
