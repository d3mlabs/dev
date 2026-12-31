# typed: strict
# frozen_string_literal: true

require_relative "artifact_store"
require_relative "dependency_target_selection"
require_relative "integration_kind"
require_relative "tap"
require_relative "brew_repository"
require_relative "brew_integration"
require_relative "brew_publisher"
require "dev/brew_env"
require_relative "git_repository"
require_relative "cmake_integration"
require_relative "luarocks_repository"
require_relative "luarocks_integration"
require_relative "ficsit_repository"
require_relative "ficsit_integration"
require_relative "gh_repository"
require_relative "gh_integration"
require_relative "gh_publisher"
require "dev/fleet/publisher"
require_relative "steam_repository"
require_relative "steam_integration"
require_relative "steam_runtime"
require_relative "ficsit_peer_layout"
require_relative "egs_integration"
require_relative "egs_publisher"
require_relative "bundler_locker"
require_relative "bundler_repository"
require_relative "bundler_integration"
require_relative "xcode_repository"
require_relative "xcode_integration"
require_relative "wwise_repository"
require_relative "wwise_integration"
require_relative "pip_repository"
require_relative "pip_integration"
require_relative "url_repository"
require_relative "oci_repository"
require_relative "image_integration"
require_relative "ghcr_publisher"
require_relative "rubygems_publisher"
require_relative "brew_cask_repository"
require_relative "brew_scheme"
require_relative "cask_scheme"
require_relative "gem_scheme"
require_relative "gem_target"
require_relative "git_scheme"
require_relative "locker"
require_relative "pep440_scheme"
require_relative "rock_scheme"
require_relative "semver_scheme"
require_relative "steam_scheme"
require_relative "tag_scheme"
require_relative "version_scheme"
require "dev/lifecycle/peer_layout"
require "dev/lifecycle/publisher"
require "dev/lifecycle/runtime"
require "dev/ui"

module Dev
  module Deps
    # The single source of truth for how each dependency type is wired.
    # Each Entry says which Repository resolves the type, which Integration
    # (if any) installs it, which Publisher (if any) is its write side (the
    # `deploy` channel a project gets by pinning the type — or, for the one
    # whose destination is the project's own repo, by declaring the
    # channel: Reach), what the type's pins are to a bare destination (a
    # Runtime a build runs in, a PeerLayout saying where a pin lives in
    # one), and which extra constructor arguments each side needs. The
    # runner derives its resolution and install tables from it, and
    # registry_consistency_test.rb fails when a repository, integration,
    # publisher, runtime or peer-layout class or a DSL verb is left
    # unwired.
    #
    # There is one integration set, for whichever host runs `dev deps
    # install`; a pin's `environments:` says where it installs.
    module Registry
      # An Entry names a channel but has no publisher to contribute it.
      # Beside Entry rather than inside it: a class body in Data.define's
      # block is lexically the module's.
      class ChannelWithoutPublisherError < ArgumentError; end

      # An Entry says how its publisher is reached but has none.
      class ReachWithoutPublisherError < ArgumentError; end

      # How a project reaches an entry's publisher — what contributes its
      # `deploy` channel.
      class Reach < T::Enum
        enums do
          # The lock pins the type, or one installing through it: the
          # store the pin resolves from is the destination (a tap, Steam,
          # SMR, rubygems.org), so the pin is the declaration.
          Pin = new("pin")
          # dev.yml declares the channel. The destination is the project's
          # own repo on the forge, which every project that releases has,
          # so no pin names it — and a head there means something only to
          # a project others depend on, so the channel is never
          # contributed unasked.
          Declaration = new("declaration")
        end
      end

      # @param symbol [Symbol] the DSL/declaration integration symbol (e.g. :brew)
      # @param repository [Class] Repository subclass that reports this type's universes
      # @param repository_needs [Array<Symbol>] extra kwargs the repository takes
      # @param scheme [Class, nil] VersionScheme subclass carrying this type's
      #   requirement semantics; nil for a purely addressable type (xcode)
      #   whose declarations carry a revision, never a requirement, or a
      #   url-shaped one whose address is the whole ask
      # @param locker [Class, nil] Locker subclass for types whose ecosystem tool
      #   owns the whole-set solve (bundler), or nil
      # @param locker_needs [Array<Symbol>] extra kwargs the locker takes
      # @param integration [Class, nil] Integration subclass that installs this
      #   type, or nil for resolve-only / container-only types
      # @param integration_needs [Array<Symbol>] extra kwargs the integration takes
      #   (beyond the always-passed repository: and store:)
      # @param install_alias [Symbol, nil] another entry's symbol whose
      #   integration instance installs this type's deps too (`:url` deps
      #   install through `:cmake`'s pipeline). The instance is shared so an
      #   integration that writes one batch artifact (deps.cmake) sees both
      #   types' deps in one install_all call. Mutually exclusive with
      #   integration.
      # @param publisher [Class, nil] the integration's write side: a class
      #   implementing Lifecycle::Publisher that ships artifacts to the
      #   destination the read side resolves from. A project whose lock pins
      #   a dependency of this type gets a `deploy` channel of this entry's
      #   name with no dev.yml line. nil for a type that is a source only.
      # @param publisher_needs [Array<Symbol>] extra kwargs the publisher takes
      # @param channel [String, nil] the name of the `deploy` channel the
      #   publisher contributes, when the destination is not called as the
      #   dependency type is: gems (`bundler`) ship to `rubygems`, an `image`
      #   is pushed to `ghcr`. nil names the channel after the entry.
      # @param reached_by [Reach] how a project reaches the publisher: by
      #   pinning the type (the default), or by declaring the channel
      # @param runtime [Class, nil] the integration's Lifecycle::Runtime: a
      #   class answering where a pin of this type materialised a game root
      #   and what platform it executes (the steam depot). `dev run` places
      #   a build's peers into it. nil for a type whose pins are no runtime.
      # @param runtime_needs [Array<Symbol>] extra kwargs the runtime takes
      # @param peer_layout [Class, nil] the integration's Lifecycle::PeerLayout:
      #   a class answering where a pin of this type lives under a runtime's
      #   root and which of its targets a destination takes (a ficsit mod
      #   under `FactoryGame/Mods/`). nil for a type whose pins no bare
      #   destination places.
      # @param peer_layout_needs [Array<Symbol>] extra kwargs the layout takes
      # @param kind [IntegrationKind] what the type's pins are to dev's
      #   policies: an interpreter (installed first, never exported), a
      #   tool under one (its closure must pin the interpreter, never
      #   exported), an image (never exported), or a package (the default:
      #   what a release exports and a destination installs)
      Entry = Data.define(
        :symbol, :repository, :repository_needs, :scheme, :locker, :locker_needs,
        :integration, :integration_needs, :install_alias, :publisher, :publisher_needs, :channel, :reached_by,
        :runtime, :runtime_needs, :peer_layout, :peer_layout_needs, :kind,
      ) do
        extend T::Sig

        # Sorbet's Data.define rewriter can't attach sigs to the generated
        # member readers (sorbet/sorbet#7272), so strict mode needs explicit
        # typed readers. Data#to_h reads members at the C level (it does not
        # call these readers), so the delegation is safe and non-recursive.
        sig { returns(Symbol) }
        def symbol
          to_h.fetch(:symbol)
        end

        sig { returns(T.class_of(Repository)) }
        def repository
          to_h.fetch(:repository)
        end

        sig { returns(T::Array[Symbol]) }
        def repository_needs
          to_h.fetch(:repository_needs)
        end

        sig { returns(T.nilable(T.class_of(VersionScheme))) }
        def scheme
          to_h.fetch(:scheme)
        end

        sig { returns(T.nilable(T.class_of(Locker))) }
        def locker
          to_h.fetch(:locker)
        end

        sig { returns(T::Array[Symbol]) }
        def locker_needs
          to_h.fetch(:locker_needs)
        end

        sig { returns(T.nilable(T.class_of(Integration))) }
        def integration
          to_h.fetch(:integration)
        end

        sig { returns(T::Array[Symbol]) }
        def integration_needs
          to_h.fetch(:integration_needs)
        end

        sig { returns(T.nilable(Symbol)) }
        def install_alias
          to_h.fetch(:install_alias)
        end

        sig { returns(T.nilable(T::Class[Lifecycle::Publisher])) }
        def publisher
          to_h.fetch(:publisher)
        end

        sig { returns(T::Array[Symbol]) }
        def publisher_needs
          to_h.fetch(:publisher_needs)
        end

        sig { returns(T.nilable(String)) }
        def channel
          to_h.fetch(:channel)
        end

        sig { returns(Reach) }
        def reached_by
          to_h.fetch(:reached_by)
        end

        sig { returns(T.nilable(T::Class[Lifecycle::Runtime])) }
        def runtime
          to_h.fetch(:runtime)
        end

        sig { returns(T::Array[Symbol]) }
        def runtime_needs
          to_h.fetch(:runtime_needs)
        end

        sig { returns(T.nilable(T::Class[Lifecycle::PeerLayout])) }
        def peer_layout
          to_h.fetch(:peer_layout)
        end

        sig { returns(T::Array[Symbol]) }
        def peer_layout_needs
          to_h.fetch(:peer_layout_needs)
        end

        sig { returns(IntegrationKind) }
        def kind
          to_h.fetch(:kind)
        end

        sig do
          params(
            symbol: Symbol,
            repository: T.class_of(Repository),
            scheme: T.nilable(T.class_of(VersionScheme)),
            integration: T.nilable(T.class_of(Integration)),
            repository_needs: T::Array[Symbol],
            locker: T.nilable(T.class_of(Locker)),
            locker_needs: T::Array[Symbol],
            integration_needs: T::Array[Symbol],
            install_alias: T.nilable(Symbol),
            publisher: T.nilable(T::Class[Lifecycle::Publisher]),
            publisher_needs: T::Array[Symbol],
            channel: T.nilable(String),
            reached_by: Reach,
            runtime: T.nilable(T::Class[Lifecycle::Runtime]),
            runtime_needs: T::Array[Symbol],
            peer_layout: T.nilable(T::Class[Lifecycle::PeerLayout]),
            peer_layout_needs: T::Array[Symbol],
            kind: IntegrationKind,
          ).void
        end
        def initialize(symbol:, repository:, scheme:, integration:,
                       repository_needs: [], locker: nil, locker_needs: [],
                       integration_needs: [], install_alias: nil, publisher: nil, publisher_needs: [], channel: nil,
                       reached_by: Reach::Pin, runtime: nil, runtime_needs: [], peer_layout: nil, peer_layout_needs: [],
                       kind: IntegrationKind::DEFAULT)
          super
          return if publisher

          raise ChannelWithoutPublisherError, "entry #{symbol} names channel #{channel.inspect} but has no publisher to contribute it" if channel
          return if reached_by == Reach::Pin

          raise ReachWithoutPublisherError, "entry #{symbol} is reached by #{reached_by.serialize} but has no publisher to reach"
        end

        # @return [Boolean] whether this type installs on a build host (an
        #   aliased type installs through its target's instance instead; an
        #   integration that installs nothing has no batch)
        sig { returns(T::Boolean) }
        def host?
          klass = integration
          !klass.nil? && klass.installs?
        end

        # @return [Boolean] whether this type has a write side: a project
        #   pinning it gets a `deploy` channel of this entry's name
        sig { returns(T::Boolean) }
        def publishes?
          !publisher.nil?
        end

        # The `deploy` channel this entry contributes, when it publishes:
        # the destination's name — the entry's own when the integration and
        # the store share it (`deploy steam` is the `steam` integration's
        # write side), the `channel:` override when they do not (`deploy
        # rubygems` is where the `bundler` type's gems go).
        #
        # @return [String]
        sig { returns(String) }
        def channel_name
          channel || symbol.to_s
        end
      end

      INTEGRATIONS = T.let(
        [
          # Gems come from rubygems.org, so the write side is the `rubygems`
          # channel, named for the store rather than for bundler, the tool.
          Entry.new(
            symbol: :bundler,
            kind: IntegrationKind::UnderInterpreter.new(interpreter: :ruby),
            repository: BundlerRepository,
            repository_needs: %i[project_root],
            scheme: GemScheme,
            locker: BundlerLocker,
            locker_needs: %i[project_root gem_targets],
            integration: BundlerIntegration,
            integration_needs: %i[project_root],
            publisher: RubygemsPublisher,
            publisher_needs: %i[project_root],
            channel: "rubygems",
          ),
          # The write side: a project pinning a formula from a tap gets
          # `deploy brew`, which points the tap's formula of each target's
          # name at that target's release asset.
          Entry.new(
            symbol: :brew,
            repository: BrewRepository,
            scheme: BrewScheme,
            integration: BrewIntegration,
            integration_needs: %i[taps project_dir project_name pin_taps brew_env],
            publisher: BrewPublisher,
            publisher_needs: %i[project_root taps],
          ),
          # Casks are declared with the brew DSL verb (cask: true) but are a
          # separate universe: Homebrew publishes no versions or bottle
          # digests for casks, so BrewRepository's formula facts don't apply.
          Entry.new(
            symbol: Dependency::CASK_INTEGRATION,
            repository: BrewCaskRepository,
            scheme: CaskScheme,
            integration: BrewIntegration,
          ),
          # The project's interpreters are brew formulae with their own
          # requirement semantics, installed through brew's instance (the
          # same install_all call, so one activation covers every keg):
          # ruby ranges over the d3mlabs tap's immutable ruby@X.Y.Z family
          # with rubygems ordering; python ranges over core's python@minor
          # family (`python "3.12"` is `~3.12`), as any versioned
          # formula. Their own symbols keep the lock legible (`ruby:` /
          # `python:` sections) and let the install step that activates an
          # interpreter key on the pin, not its name.
          Entry.new(
            symbol: :ruby,
            kind: IntegrationKind::Interpreter.new,
            repository: BrewRepository,
            scheme: GemScheme,
            integration: nil,
            install_alias: :brew,
          ),
          Entry.new(
            symbol: :python,
            kind: IntegrationKind::Interpreter.new,
            repository: BrewRepository,
            scheme: BrewScheme,
            integration: nil,
            install_alias: :brew,
          ),
          Entry.new(
            symbol: :cmake,
            repository: GitRepository,
            scheme: GitScheme,
            integration: CmakeIntegration,
            integration_needs: %i[project_root],
          ),
          # url deps are declared with the cmake DSL verb (url:) but are a
          # separate universe: the URL is the entire address and the artifact
          # behind it is the one version, downloaded and TOFU-hashed by find.
          # Scheme-less — a url declaration carries no requirement (the tag:
          # label is naming, not selection) — and installed through cmake's
          # integration instance so a mixed project generates one deps.cmake.
          Entry.new(
            symbol: :url,
            repository: UrlRepository,
            scheme: nil,
            integration: nil,
            install_alias: :cmake,
          ),
          Entry.new(
            symbol: :luarocks,
            repository: LuaRocksRepository,
            scheme: RockScheme,
            integration: LuaRocksIntegration,
            integration_needs: %i[project_root],
          ),
          # The write side is the read side's class: one API, one client,
          # one credential. A project pinning a mod gets `deploy ficsit`,
          # which merges its per-target Alpakit zips into SMR's multi-target
          # zip and uploads a version. The class takes the terminal a
          # first-time key is onboarded at, so both sides are built with it.
          # A mod is a peer of the mods built against it: the layout says
          # it lives under the game root's `FactoryGame/Mods/`, so `dev run`
          # and a `deploy` script's stage place it there.
          Entry.new(
            symbol: :ficsit,
            repository: FicsitRepository,
            repository_needs: %i[ui],
            scheme: SemverScheme,
            integration: FicsitIntegration,
            integration_needs: %i[target_selection],
            publisher: FicsitRepository,
            publisher_needs: %i[ui],
            peer_layout: FicsitPeerLayout,
            peer_layout_needs: %i[project_root store],
          ),
          # The write side is the project's own releases on the forge: a
          # project declaring `deploy gh` gets the publisher that moves the
          # channel's head — the series tag and the latest designation —
          # to a release it cut. No pin reaches it: every project that
          # releases has the destination, and only a project others
          # depend on wants a head there.
          Entry.new(
            symbol: :gh,
            repository: GhRepository,
            scheme: TagScheme,
            integration: GhIntegration,
            integration_needs: %i[project_root],
            publisher: GhPublisher,
            publisher_needs: %i[project_root],
            reached_by: Reach::Declaration,
          ),
          # A fleet's hosts (plans#105; dev#1084): a fleet repo declaring
          # `deploy runners` gets the publisher that converges the plan's
          # runner groups at GitHub and lands `dev runner apply` on every
          # host through its management slot. Nothing to pin — there is no
          # package universe behind it, so the repository is the bare base
          # — and no integration: the whole of it lives in Dev::Fleet.
          Entry.new(
            symbol: :runners,
            repository: Repository,
            scheme: nil,
            integration: nil,
            publisher: Dev::Fleet::Publisher,
            publisher_needs: %i[project_root ui],
            reached_by: Reach::Declaration,
          ),
          # The write side is the repository class: one client (steamcmd)
          # reads a depot and uploads a build. Both sides are built with
          # the terminal the build account is onboarded at.
          # A depot is a runtime: the install it provisions is the game
          # root `dev run` places a build's peers into.
          Entry.new(
            symbol: :steam,
            repository: SteamRepository,
            repository_needs: %i[ui],
            scheme: SteamScheme,
            integration: SteamIntegration,
            publisher: SteamRepository,
            publisher_needs: %i[ui],
            runtime: SteamRuntime,
            runtime_needs: %i[store],
          ),
          # The Epic Games Store's tooling: BuildPatchTool is the one
          # declarable dependency (a url-shaped universe, TOFU-hashed, no
          # scheme) installed as a store tree, and pinning it gives a project
          # its `deploy egs` channel. The write side is its own class: the
          # read side's client is curl, the write side's is the tool under
          # the product's credentials.
          Entry.new(
            symbol: :egs,
            repository: UrlRepository,
            scheme: nil,
            integration: EgsIntegration,
            publisher: EgsPublisher,
            publisher_needs: %i[project_root ui],
          ),
          Entry.new(
            symbol: :xcode,
            repository: XcodeRepository,
            # Purely addressable: the DSL mints the exact version as the
            # declaration's revision, so no requirement ever needs evaluating.
            scheme: nil,
            integration: XcodeIntegration,
            integration_needs: %i[project_root],
          ),
          Entry.new(
            symbol: :wwise,
            repository: WwiseRepository,
            # Purely addressable, like xcode: Audiokinetic's version list is
            # behind a login, so the DSL mints the SDK version as the revision.
            scheme: nil,
            integration: WwiseIntegration,
          ),
          Entry.new(
            symbol: :pip,
            kind: IntegrationKind::UnderInterpreter.new(interpreter: :python),
            repository: PipRepository,
            scheme: Pep440Scheme,
            integration: PipIntegration,
            integration_needs: %i[project_root],
          ),
          # An environment image's floor: the tag is the whole ask (url
          # model, so no scheme), resolved to the digest the registry serves.
          # Nothing installs it — the container layer reads the pin and
          # builds or pulls the image from it — so its integration stamps
          # the lock and has no install batch. The write side is the
          # registry the floor is pulled from: the `ghcr` channel.
          Entry.new(
            symbol: :image,
            kind: IntegrationKind::Image.new,
            repository: OciRepository,
            scheme: nil,
            integration: ImageIntegration,
            publisher: GhcrPublisher,
            channel: "ghcr",
          ),
        ].freeze,
        T::Array[Entry],
      )

      class << self
        extend T::Sig

        # What each integration's pins are to dev's policies, by symbol —
        # the table LockfileService (interpreters first), Closure (a tool
        # under an interpreter needs it pinned) and ExportedPins (packages
        # export, nothing else) read.
        #
        # @return [Hash{Symbol => IntegrationKind}]
        sig { returns(T::Hash[Symbol, IntegrationKind]) }
        def kinds
          INTEGRATIONS.to_h { |entry| [entry.symbol, entry.kind] }
        end

        # Build the integration-type -> Repository hash the Resolver consumes.
        #
        # @param project_root [Pathname] project root (threaded to repositories that need it)
        # @param ui [Dev::Ui] the terminal a repository that is also a
        #   publisher onboards a first-time credential at (threaded likewise)
        # @return [Hash{Symbol => Repository}]
        sig { params(project_root: Pathname, ui: Dev::Ui).returns(T::Hash[Symbol, Repository]) }
        def repositories(project_root:, ui:)
          context = { project_root:, ui: }
          INTEGRATIONS.to_h { |entry| [entry.symbol, build_repository(entry, context)] }
        end

        # Build the integration-type -> VersionScheme hash the Resolver consumes.
        # Schemes are stateless domain services with no context at all.
        # Scheme-less (purely addressable, url-shaped) types are absent from
        # the hash, so a requirement against one fails the Resolver's
        # no-scheme-registered check loudly.
        #
        # @return [Hash{Symbol => VersionScheme}]
        sig { returns(T::Hash[Symbol, VersionScheme]) }
        def schemes
          INTEGRATIONS.each_with_object({}) do |entry, schemes|
            scheme = entry.scheme
            next unless scheme

            schemes[entry.symbol] = scheme.new
          end
        end

        # Build the integration-type -> Locker hash for types whose ecosystem
        # tool owns the whole-set solve. dev deps update runs these before the
        # Resolver so each tool lockfile is materialized when find reads it.
        #
        # @param project_root [Pathname] project root (threaded to lockers that need it)
        # @param gem_targets [Array<GemTarget>] the project's gem targets (threaded to the locker
        #   whose Gemfile and gemspecs they shape, dev#941)
        # @return [Hash{Symbol => Locker}]
        sig { params(project_root: Pathname, gem_targets: T::Array[GemTarget]).returns(T::Hash[Symbol, Locker]) }
        def lockers(project_root:, gem_targets: [])
          context = { project_root:, gem_targets: }
          INTEGRATIONS.each_with_object({}) do |entry, lockers|
            locker = entry.locker
            next unless locker

            # T.unsafe: the keyword set is runtime-selected (locker_needs);
            # the locker constructors' own sigs validate at runtime.
            lockers[entry.symbol] = T.unsafe(locker).new(**T.unsafe(context).slice(*entry.locker_needs))
          end
        end

        # Every integration symbol → the Integration class that installs it,
        # the input to the needs table (IntegrationNeeds). An aliased type
        # maps to its target's class, since its pins install through that
        # instance. Built-in entries only.
        #
        # @return [Hash{Symbol => Class}]
        sig { returns(T::Hash[Symbol, T.class_of(Integration)]) }
        def integration_classes
          INTEGRATIONS.each_with_object({}) do |entry, classes|
            klass = entry.integration || alias_target(entry)&.integration
            classes[entry.symbol] = klass if klass
          end
        end

        # Build the integration-type -> Integration hash of every built-in
        # integration: the ones that install on this build host and the ones
        # with a say in the lock alone (ImageIntegration). What `dev deps
        # update` hands the lock service.
        #
        # @param project_root [Pathname] project root (threaded to integrations that need it)
        # @param project_name [String] the project's package identity (dev.yml `name`)
        # @param store [ArtifactStore] where installed trees and downloaded blobs live
        # @param ui [Dev::Ui] what every integration says its install through
        # @param taps [Array<Tap>] Homebrew taps for the brew integration
        # @param pin_taps [Boolean] brew installs from taps checked out at the lock's commits
        # @param target_selection [DependencyTargetSelection] which of a
        #   pin's locked targets the install fetches (FicsitIntegration)
        # @return [Hash{Symbol => Integration}]
        sig do
          params(
            project_root: Pathname,
            project_name: String,
            store: ArtifactStore,
            ui: Dev::Ui,
            taps: T::Array[Tap],
            pin_taps: T::Boolean,
            target_selection: DependencyTargetSelection,
          ).returns(T::Hash[Symbol, Integration])
        end
        def integrations(project_root:, project_name:, store:, ui:, taps: [], pin_taps: false, target_selection: DependencyTargetSelection::ALL)
          integrations_for(
            INTEGRATIONS.reject { |entry| entry.integration.nil? },
            project_root:, project_name:, store:, ui:, taps:, pin_taps:, target_selection:,
          )
        end

        # Build the integration-type -> Integration hash for `dev deps install`
        # on this build host — the same set on a workstation, a box and inside
        # a build container, each against its own data root.
        #
        # @param project_root [Pathname] project root (threaded to integrations that need it)
        # @param project_name [String] the project's package identity (dev.yml
        #   `name`): what keys the project's own state in the store (the venv)
        # @param store [ArtifactStore] where installed trees and downloaded blobs live (passed to every integration)
        # @param ui [Dev::Ui] what every integration says its install through
        # @param taps [Array<Tap>] Homebrew taps for the brew integration
        # @param pin_taps [Boolean] brew installs from taps checked out at the
        #   lock's commits (BrewIntegration), not brew's API
        # @param target_selection [DependencyTargetSelection] which of a
        #   pin's locked targets this install fetches — what the environment
        #   executes and what the ask's targets build for (FicsitIntegration);
        #   every target unless the install says
        # @return [Hash{Symbol => Integration}]
        sig do
          params(
            project_root: Pathname,
            project_name: String,
            store: ArtifactStore,
            ui: Dev::Ui,
            taps: T::Array[Tap],
            pin_taps: T::Boolean,
            target_selection: DependencyTargetSelection,
          ).returns(T::Hash[Symbol, Integration])
        end
        def host_integrations(project_root:, project_name:, store:, ui:, taps: [], pin_taps: false, target_selection: DependencyTargetSelection::ALL)
          integrations_for(INTEGRATIONS.select(&:host?), project_root:, project_name:, store:, ui:, taps:, pin_taps:, target_selection:)
        end

        # Build the channel-name -> Publisher hash of the write sides the
        # project reaches: every publishing entry reached by a pin — its
        # type pinned, directly or through an alias (a project pinning only
        # `ruby` installs it through brew, so brew's publisher is its too)
        # — or by a declaration — its channel declared in dev.yml
        # (Reach). The pin-reached ones are the channels `deploy`
        # contributes with no dev.yml line. Built-in entries only.
        #
        # @param project_root [Pathname] project root (threaded to publishers that need it)
        # @param pinned [Array<Symbol>] the integration types the lock pins
        # @param declared [Array<String>] the channel names dev.yml declares
        # @param ui [Dev::Ui] the terminal a publisher onboards a first-time
        #   credential at (threaded to publishers that prompt)
        # @param taps [Array<Tap>] the taps the lock pins formulae from (the
        #   brew publisher's destination)
        # @param entries [Array<Entry>] the table to read (tests substitute one)
        # @return [Hash{String => Lifecycle::Publisher}] in table order
        sig do
          params(
            project_root: Pathname, pinned: T::Array[Symbol], ui: Dev::Ui, declared: T::Array[String], taps: T::Array[Tap], entries: T::Array[Entry],
          ).returns(T::Hash[String, Lifecycle::Publisher])
        end
        def publishers(project_root:, pinned:, ui:, declared: [], taps: [], entries: INTEGRATIONS)
          context = { project_root:, taps:, ui: }
          pin_reached = entries.select { |entry| pinned.include?(entry.symbol) }.flat_map { |entry| [entry.symbol, entry.install_alias].compact }
          entries.select { |entry| entry.publishes? && reached?(entry, pin_reached:, declared:) }.to_h do |entry|
            # T.unsafe: the keyword set is runtime-selected (publisher_needs);
            # the publisher constructors' own sigs validate at runtime.
            publisher = T.unsafe(T.must(entry.publisher)).new(**T.unsafe(context).slice(*entry.publisher_needs))
            [entry.channel_name, T.let(publisher, Lifecycle::Publisher)]
          end
        end

        # Every channel a table ships to by a pin, with the types whose
        # pin reaches its publisher: the entry's own, and each entry that
        # installs through it (`ruby` → brew). What a project must pin for
        # a channel it declares without `run:`; a name absent here is one
        # this dev ships no pin-reached publisher for. A channel reached
        # by declaration is not here: declaring it is what reaches it, so
        # there is no pin to name.
        #
        # @param entries [Array<Entry>] the table to read (tests substitute one)
        # @return [Hash{String => Array<Symbol>}] channel name => types, in table order
        sig { params(entries: T::Array[Entry]).returns(T::Hash[String, T::Array[Symbol]]) }
        def publisher_reach(entries: INTEGRATIONS)
          entries.select { |entry| entry.publishes? && entry.reached_by == Reach::Pin }.to_h do |entry|
            [entry.channel_name, [entry.symbol] + entries.select { |other| other.install_alias == entry.symbol }.map(&:symbol)]
          end
        end

        # Build the integration-type -> Lifecycle::Runtime hash of the types
        # whose pins materialise a game root: what `dev run` looks for
        # among a target's closure.
        #
        # @param store [ArtifactStore] where installed trees live
        # @return [Hash{Symbol => Lifecycle::Runtime}] in table order
        sig { params(store: ArtifactStore).returns(T::Hash[Symbol, Lifecycle::Runtime]) }
        def runtimes(store:)
          context = { store: }
          INTEGRATIONS.each_with_object({}) do |entry, runtimes|
            runtime = entry.runtime
            next unless runtime

            # T.unsafe: the keyword set is runtime-selected (runtime_needs);
            # the runtime constructors' own sigs validate at runtime.
            runtimes[entry.symbol] = T.let(T.unsafe(runtime).new(**T.unsafe(context).slice(*entry.runtime_needs)), Lifecycle::Runtime)
          end
        end

        # Build the integration-type -> Lifecycle::PeerLayout hash of the
        # types whose pins a bare destination places: what PeerPlacement
        # asks for each exported pin.
        #
        # @param project_root [Pathname] the checkout whose lock a layout reads a pin's facts from
        # @param store [ArtifactStore] where the pins' artifacts live
        # @return [Hash{Symbol => Lifecycle::PeerLayout}] in table order
        sig { params(project_root: Pathname, store: ArtifactStore).returns(T::Hash[Symbol, Lifecycle::PeerLayout]) }
        def peer_layouts(project_root:, store:)
          context = { project_root:, store: }
          INTEGRATIONS.each_with_object({}) do |entry, layouts|
            layout = entry.peer_layout
            next unless layout

            # T.unsafe: the keyword set is runtime-selected (peer_layout_needs);
            # the layout constructors' own sigs validate at runtime.
            layouts[entry.symbol] = T.let(T.unsafe(layout).new(**T.unsafe(context).slice(*entry.peer_layout_needs)), Lifecycle::PeerLayout)
          end
        end

        private

        # Whether a project reaches a publishing entry's publisher, by the
        # way the entry says it is reached.
        #
        # @param entry [Entry] a publishing entry
        # @param pin_reached [Array<Symbol>] the types the lock pins, with the targets they install through
        # @param declared [Array<String>] the channel names dev.yml declares
        # @return [Boolean]
        sig { params(entry: Entry, pin_reached: T::Array[Symbol], declared: T::Array[String]).returns(T::Boolean) }
        def reached?(entry, pin_reached:, declared:)
          reach = entry.reached_by
          case reach
          when Reach::Pin then pin_reached.include?(entry.symbol)
          when Reach::Declaration then declared.include?(entry.channel_name)
          else
            # simplecov:disable — the enum has no other member; T.absurd
            # keeps the static proof.
            T.absurd(reach)
            # simplecov:enable
          end
        end

        # Instantiate the given entries' integrations, then alias the types
        # that install through another entry's instance.
        #
        # @param entries [Array<Entry>] the entries that install
        # @param project_root [Pathname]
        # @param project_name [String]
        # @param store [ArtifactStore]
        # @param ui [Dev::Ui]
        # @param taps [Array<Tap>]
        # @param pin_taps [Boolean]
        # @param target_selection [DependencyTargetSelection]
        # @return [Hash{Symbol => Integration}]
        sig do
          params(
            entries: T::Array[Entry],
            project_root: Pathname,
            project_name: String,
            store: ArtifactStore,
            ui: Dev::Ui,
            taps: T::Array[Tap],
            pin_taps: T::Boolean,
            target_selection: DependencyTargetSelection,
          ).returns(T::Hash[Symbol, Integration])
        end
        def integrations_for(entries, project_root:, project_name:, store:, ui:, taps:, pin_taps:, target_selection:)
          context = {
            project_root:,
            project_dir: project_root,
            project_name:,
            taps:,
            pin_taps:,
            target_selection:,
            ui:,
            brew_env: BrewEnv.new(path: BrewEnv.user_file),
          }
          integrations = entries.to_h do |entry|
            # T.unsafe: each entry's constructor takes a runtime-selected
            # keyword set (integration_needs), which Sorbet cannot check
            # statically; the constructors' own sigs validate at runtime.
            integration = T.unsafe(T.must(entry.integration)).new(
              repository: build_repository(entry, context),
              store:,
              ui:,
              **T.unsafe(context).slice(*entry.integration_needs),
            )
            [entry.symbol, integration]
          end

          # Aliased types share their target's INSTANCE (not just its class):
          # the Installer groups dispatch by instance, so both types' deps
          # arrive in one install_all call and batch artifacts stay whole.
          # An alias whose target has no integration is absent too.
          INTEGRATIONS.each do |entry|
            alias_target = entry.install_alias
            next unless alias_target && integrations.key?(alias_target)

            integrations[entry.symbol] = integrations.fetch(alias_target)
          end
          integrations
        end

        # The entry an aliased type installs through, if the entry is aliased.
        #
        # @param entry [Entry]
        # @return [Entry, nil]
        sig { params(entry: Entry).returns(T.nilable(Entry)) }
        def alias_target(entry)
          target = entry.install_alias
          return nil unless target

          INTEGRATIONS.find { |candidate| candidate.symbol == target }
        end

        # @param entry [Entry]
        # @param context [Hash{Symbol => Object}] available constructor arguments
        # @return [Repository]
        sig { params(entry: Entry, context: T::Hash[Symbol, T.untyped]).returns(Repository) }
        def build_repository(entry, context)
          # T.unsafe: the keyword set is runtime-selected (repository_needs);
          # the repository constructors' own sigs validate at runtime.
          entry.repository.new(**T.unsafe(context).slice(*entry.repository_needs))
        end
      end
    end
  end
end
