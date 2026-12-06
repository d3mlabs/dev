# typed: strict
# frozen_string_literal: true

require_relative "selection_rule"
require_relative "declaration"
require_relative "declarations"
require_relative "dependency"
require_relative "package"
require_relative "scoped_declaration"
require_relative "package_address"
require_relative "package_id"
require_relative "package_version"
require_relative "repository"
require_relative "requirement"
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
    # a mod). The *needs table* is the integration's edge: an integration's
    # own dependencies.rb exports the tooling it shells to (xcode needs
    # `brew "xcodes"`), and every declaration of that integration pulls those
    # exports into the project's lock as ordinary pins in their channel, in
    # the using declaration's scope, with provenance (`needed_by`) the
    # installer orders by. See docs/deps-architecture.md.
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
      # manifest line does (name, then channel), and the integration whose
      # need disagreed when the second ask came from one.
      class ConflictingDeclarationError < StandardError
        extend T::Sig

        sig { returns(PackageId) }
        attr_reader :id

        sig { returns(T::Array[Ask]) }
        attr_reader :asks

        sig { returns(T.nilable(Symbol)) }
        attr_reader :needed_by

        # @param id [PackageId] the package declared twice
        # @param asks [Array<Ask>] the disagreeing asks, in declaration order
        # @param needed_by [Symbol, nil] the integration whose need disagreed, if any
        sig { params(id: PackageId, asks: T::Array[Ask], needed_by: T.nilable(Symbol)).void }
        def initialize(id:, asks:, needed_by: nil)
          @id = id
          @asks = asks
          @needed_by = needed_by
          message = "#{id.name} (#{id.integration}) is declared with disagreeing asks: " \
            "#{asks.map(&:inspect).join(" vs ")}"
          message += " (needed by #{needed_by})" if needed_by
          super(message)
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

      # @param repositories [Hash{Symbol => Repository}] integration type → repository
      # @param schemes [Hash{Symbol => VersionScheme}] integration type → requirement semantics
      # @param needs [Hash{Symbol => Array<ScopedDeclaration>}] integration
      #   type → the declarations its own manifest exports
      #   (IntegrationNeeds#table); absent means the integration needs no
      #   tooling of its own
      sig do
        params(
          repositories: T::Hash[Symbol, Repository],
          schemes: T::Hash[Symbol, VersionScheme],
          needs: T::Hash[Symbol, T::Array[ScopedDeclaration]],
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
      # integration as parent: each export of its manifest is queued under
      # the using declaration's scope (narrowed by the need's own host/env,
      # if it states any), and the pin it resolves to records the integration
      # under `needed_by`. A project declaring the same tool itself merges
      # with the need when the asks agree and is a ConflictingDeclarationError
      # when they do not — the Gemfile convention: the library declares, the
      # project locks, and two asks for one package must be one ask.
      #
      # @param declarations [Array<ScopedDeclaration>] declared dependencies to resolve
      # @return [Array<Dependency>] one pin per package identity
      # @raise [ConflictingDeclarationError] if one package is declared with
      #   disagreeing asks, by the project or by an integration's manifest
      # @raise [UnknownIntegrationError] if a declaration's integration has no repository
      # @raise [UnsupportedRequirementError] if a declaration's channel cannot evaluate its requirement
      # @raise [NoSatisfyingVersionError] if a declaration cannot be satisfied
      # @raise [StandardError] a repository's failure to read its universe
      sig { params(declarations: T::Array[ScopedDeclaration]).returns(T::Array[Dependency]) }
      def resolve(declarations)
        asks = reject_conflicts(declarations)

        platforms = declared_platforms(declarations)
        pins = T.let({}, T::Hash[PackageId, Dependency])
        needed_by = T.let({}, T::Hash[PackageId, T::Array[Symbol]])
        queue = declarations.dup

        while (decl = queue.shift)
          id = decl.id
          next if pins.key?(id)

          declared = platforms[id] || []
          picked = decl.revision ? Pick.new(version: address(decl)) : choose(decl, declared)
          pins[id] = mint(picked, decl, declared)
          queue.concat(universe_edges(picked.version, decl))
          queue.concat(needs_under(decl, asks, needed_by))
        end

        stamp_provenance(pins, needed_by)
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
      # a dep only needed in one group/host/env can't need its transitive
      # closure anywhere else. Each Declaration arrives finished from the
      # Repository (integration stamped, requirement normalized); only the
      # context is stamped here, because context is a property of the path,
      # not of the fact.
      #
      # @param chosen [PackageVersion] the version just pinned
      # @param decl [ScopedDeclaration] the declaration it satisfies
      # @return [Array<ScopedDeclaration>] the edges to queue
      sig { params(chosen: PackageVersion, decl: ScopedDeclaration).returns(T::Array[ScopedDeclaration]) }
      def universe_edges(chosen, decl)
        case (claim = chosen.declarations)
        when Declarations::Resolved
          claim.declarations.map { |edge| ScopedDeclaration.new(declaration: edge, scope: decl.scope) }
        when Declarations::ToolOwned
          # The ecosystem's tool owns the closure; there is nothing to walk.
          []
        else
          T.absurd(claim)
        end
      end

      # The needs of the declaration's integration, as requirements under
      # the declaration's context. A need whose own host/env is disjoint from
      # the parent's applies nowhere beneath it and is skipped (a darwin-only
      # tool under a linux-only use); the rest are checked against every ask
      # seen so far and recorded as needed by this integration — recorded
      # even when the package is already resolved, so the provenance is
      # complete whichever path reached it first.
      #
      # @param decl [ScopedDeclaration] the using declaration (the parent)
      # @param asks [Hash{PackageId => Ask}] every ask seen so far, by package; grown here
      # @param needed_by [Hash{PackageId => Array<Symbol>}] provenance under construction; grown here
      # @return [Array<ScopedDeclaration>] the needs to queue
      # @raise [ConflictingDeclarationError] if a need disagrees with an earlier ask
      sig do
        params(
          decl: ScopedDeclaration,
          asks: T::Hash[PackageId, Ask],
          needed_by: T::Hash[PackageId, T::Array[Symbol]],
        ).returns(T::Array[ScopedDeclaration])
      end
      def needs_under(decl, asks, needed_by)
        @needs.fetch(decl.integration, []).filter_map do |need|
          scope = need.scope.under(decl.scope)
          next if scope.nil?

          reject_disagreement(need, asks, needed_by_integration: decl.integration)
          scoped = need.with_scope(scope)
          (needed_by[scoped.id] ||= []) << decl.integration
          scoped
        end
      end

      # Write each pin's provenance: the integrations whose manifests need
      # the package, sorted, so the lock reads the same whichever order the
      # walk ran.
      #
      # @param pins [Hash{PackageId => Dependency}] the walk's pins
      # @param needed_by [Hash{PackageId => Array<Symbol>}] provenance per package
      # @return [Array<Dependency>] the pins, provenance stamped
      sig do
        params(
          pins: T::Hash[PackageId, Dependency],
          needed_by: T::Hash[PackageId, T::Array[Symbol]],
        ).returns(T::Array[Dependency])
      end
      def stamp_provenance(pins, needed_by)
        pins.map do |id, pin|
          next pin unless needed_by.key?(id)

          pin.with(metadata: pin.metadata.merge(Dependency::NEEDED_BY => needed_by.fetch(id).map(&:to_s).uniq.sort))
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
      # scheme) and publish every explicitly requested platform, and let
      # the SelectionRule choose among them: the greatest the universe's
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
      # @param platforms [Array<String, nil>] union of the declaring groups'
      #   platforms; nil entries mean "the integration's default"
      # @return [Pick] the chosen version with the rule that chose it
      # @raise [UnknownIntegrationError] if the repository is unwired
      # @raise [UnsupportedRequirementError] if the channel cannot evaluate the requirement
      # @raise [NoSatisfyingVersionError] if nothing in the universe qualifies,
      #   or nothing the heads admit does
      sig do
        params(
          decl: ScopedDeclaration,
          platforms: T::Array[T.nilable(String)],
        ).returns(Pick)
      end
      def choose(decl, platforms)
        repository = @repositories[decl.integration]
        raise UnknownIntegrationError, "no repository registered for #{decl.integration.inspect}" unless repository

        scheme = @schemes[decl.integration]
        reject_unsupported(decl, scheme)

        package = repository.find(decl.address)
        if scheme && (reason = scheme.refusal(name: decl.name, requirement: decl.requirement, versions: package.versions))
          raise UnsupportedRequirementError, reason
        end

        explicit = platforms.compact
        candidates = package.versions.select do |version|
          (scheme.nil? || satisfies?(scheme, version, decl.requirement)) &&
            publishes_platforms?(version, explicit)
        end
        raise NoSatisfyingVersionError, no_satisfying_message(decl, package, explicit, scheme) if candidates.empty?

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

      # Does the version publish every explicitly requested platform? Versions
      # that declare no platforms at all are platform-agnostic and always
      # qualify.
      #
      # @param version [PackageVersion] the candidate
      # @param explicit [Array<String>] explicitly requested platform names
      # @return [Boolean]
      sig { params(version: PackageVersion, explicit: T::Array[String]).returns(T::Boolean) }
      def publishes_platforms?(version, explicit)
        explicit.empty? || version.platforms.empty? || (explicit - version.platforms).empty?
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
      # install facts against the declared platforms.
      #
      # @param picked [Pick] the version the resolver picked, and the rule that picked it
      # @param decl [ScopedDeclaration] the declaration it satisfies
      # @param platforms [Array<String, nil>] union of the declaring groups' platforms
      # @return [Dependency]
      sig do
        params(
          picked: Pick,
          decl: ScopedDeclaration,
          platforms: T::Array[T.nilable(String)],
        ).returns(Dependency)
      end
      def mint(picked, decl, platforms)
        chosen = picked.version
        metadata = chosen.metadata.merge(decl.materialization)
        pin_version = chosen.version.empty? ? metadata.delete("version_label") : chosen.version
        hash = chosen.digest
        if chosen.artifacts.any? && (platforms.any? { |p| !p.nil? } || metadata.key?("target") || chosen.platforms.any?)
          hash = project_artifacts(metadata, chosen, platforms)
        end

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
        dependency = dependency.with(post_install: decl.post_install) if decl.post_install
        attach_install_scoping(dependency, decl)
      end

      # Project the chosen version's per-platform artifacts (universe facts)
      # into the pin's install facts. A version that publishes named
      # platforms gets a block of them, which is what its integration
      # installs from (dev#832); the block covers:
      #
      # - the declared platforms, when a declaring group names one (a nil
      #   entry — a group without one — falls back to the materialization's
      #   "target");
      # - else the materialization's "target" alone — the artifact the
      #   declaration asked for when no group platform says otherwise;
      # - else every platform the version publishes — the lock describes the
      #   universe, not the machine that wrote it, so a brew formula's pin is
      #   the same whether a Mac or a Linux box ran `dev deps update`.
      #
      # The block is keyed as the version names its variants: a version
      # whose variants are dev targets (`PackageVersion#targets`: a ficsit
      # mod's `SML-win64`, `SML-server-linux64`) gets a `targets` block
      # keyed by those names, so the lock speaks dev's target grammar and
      # the publisher's spelling stays inside its integration; a version
      # whose variants are the publisher's own names (brew's bottle tags)
      # gets a `platforms` block keyed by those.
      #
      # A version without named platforms (url-style) takes the single-target
      # shape: its one default artifact's digest is the pin's hash.
      #
      # Lives here, not in a Repository: which targets a pin describes is a
      # property of the declarations meeting the version, and a repository
      # never sees declarations.
      #
      # @param metadata [Hash] the pin metadata under construction (mutated)
      # @param chosen [PackageVersion] the chosen version
      # @param platforms [Array<String, nil>] declared platforms; nil entries
      #   fall back to the materialization's "target"
      # @return [String, nil] the pin's integrity hash
      sig do
        params(
          metadata: T::Hash[String, T.untyped],
          chosen: PackageVersion,
          platforms: T::Array[T.nilable(String)],
        ).returns(T.nilable(String))
      end
      def project_artifacts(metadata, chosen, platforms)
        default_target = metadata["target"]
        explicit = platforms.any? { |p| !p.nil? }

        if chosen.platforms.any?
          names = if explicit
            platforms.map { |p| p.nil? ? default_target : p }.compact.uniq
          elsif default_target
            [default_target]
          else
            chosen.platforms
          end
          by_platform = names.each_with_object({}) do |name, acc|
            artifact = chosen.artifacts[name]
            acc[name] = { "hash" => artifact.digest, "link" => artifact.uri } if artifact
          end
          if chosen.targets.any?
            metadata[Dependency::TARGETS] = chosen.targets.filter_map do |target, platform|
              [target, by_platform.fetch(platform)] if by_platform.key?(platform)
            end.to_h
          else
            metadata["platforms"] = by_platform
          end
          # The block replaces the single-target shape; no one target is THE pin.
          metadata.delete("target")
          nil
        else
          artifact = chosen.artifacts[default_target] || chosen.artifacts.values.first
          artifact&.digest
        end
      end

      # Reject sets where one package is declared with disagreeing asks —
      # requirement, options, coordinate, revision, or materialization. A dep declared in several
      # groups resolves once, so agreement is the precondition for that single
      # resolution being right for everyone; disagreeing asset globs would
      # otherwise let one row's materialization win silently. Grouping is per
      # (integration, name): the same name under two integrations is two
      # packages, free to carry different asks. (Platform, group, host, and
      # env may differ — they are axes, not asks.)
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

      # Hold a need to the ask already made for its package, if any: a
      # project that declares the tool an integration needs merges with the
      # need when the asks agree and conflicts when they do not. A need for a
      # package nobody asked for yet becomes the ask later needs are held to.
      #
      # @param need [ScopedDeclaration] the need an integration's manifest exports
      # @param asks [Hash{PackageId => Ask}] every ask seen so far; grown here
      # @param needed_by_integration [Symbol] the integration whose manifest exports the need
      # @return [void]
      # @raise [ConflictingDeclarationError] if the need disagrees with the earlier ask
      sig do
        params(
          need: ScopedDeclaration,
          asks: T::Hash[PackageId, Ask],
          needed_by_integration: Symbol,
        ).void
      end
      def reject_disagreement(need, asks, needed_by_integration:)
        earlier = asks[need.id]
        if earlier && earlier != ask(need)
          raise ConflictingDeclarationError.new(id: need.id, asks: [earlier, ask(need)], needed_by: needed_by_integration)
        end

        asks[need.id] = ask(need)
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

      # Stamp the declaration's install-scoping axes (host, env) onto the
      # resolved dependency's metadata so they serialize into the lockfile and
      # the installer can filter on them. Done here, uniformly, so no
      # repository has to know these axes exist — a repository resolves what a
      # dep IS; where it installs is resolver/installer plumbing.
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

      # Collect, per package (integration + name), the platforms of every group
      # that declares it (preserving nils, which mean "integration default").
      # This is how the same dep declared in two groups gets resolved for the
      # union of their platforms without per-dep platform lists — scoped per
      # integration so one ecosystem's platform pins never leak into another's.
      #
      # @param declarations [Array<ScopedDeclaration>]
      # @return [Hash{Array(Symbol, String) => Array<String, nil>}]
      #   (integration, name) → de-duped platform list
      sig do
        params(
          declarations: T::Array[ScopedDeclaration],
        ).returns(T::Hash[PackageId, T::Array[T.nilable(String)]])
      end
      def declared_platforms(declarations)
        result = Hash.new { |h, k| h[k] = [] }
        declarations.each { |decl| result[decl.id] << decl.platform }
        result.transform_values(&:uniq)
      end

      # A NoSatisfyingVersionError message that says why: what was asked,
      # what the universe held. When the requirement alone rules out every
      # version (not the platform filter), the scheme gets first say
      # (VersionScheme#unsatisfied) — a fact-matching ecosystem can name
      # the fact that moved where a count cannot.
      #
      # @param decl [ScopedDeclaration]
      # @param package [Package]
      # @param explicit [Array<String>] explicitly requested platforms
      # @param scheme [VersionScheme, nil] the integration's semantics, if any
      # @return [String]
      sig do
        params(
          decl: ScopedDeclaration,
          package: Package,
          explicit: T::Array[String],
          scheme: T.nilable(VersionScheme),
        ).returns(String)
      end
      def no_satisfying_message(decl, package, explicit, scheme)
        if scheme && package.versions.none? { |version| satisfies?(scheme, version, decl.requirement) }
          explained = scheme.unsatisfied(name: decl.name, requirement: decl.requirement, versions: package.versions)
          return explained if explained
        end

        wanted = decl.requirement.any? ? "any version" : "`#{decl.requirement}`"
        wanted += " on #{explicit.join(", ")}" unless explicit.empty?
        "no version of #{decl.name} satisfies #{wanted} " \
          "(universe: #{package.versions.size} version(s))"
      end
    end
  end
end
