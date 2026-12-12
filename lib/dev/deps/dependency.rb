# typed: false
# frozen_string_literal: true

require_relative "package_id"
require_relative "environment"
require_relative "scope"

module Dev
  module Deps
    # Fully resolved, immutable reference to a single dependency.
    # Every field is set at fetch time and never changes.
    #
    # - name:         dependency name (e.g. "boost", "luaunit")
    # - integration:  symbol identifying the Integration type (:cmake, :luarocks, :brew, …)
    # - group:        the group it was declared in (:project, :test, :build, …) — selection only,
    #                 never install order
    # - version:      exact version string (tag, semver, commit SHA — depends on repo type)
    # - hash:         integrity hash ("SHA256=…") computed during fetch
    # - source:       the fully qualified reference the integration's service takes to
    #                 return exactly this artifact (a commit SHA, an image digest,
    #                 `name==version`, `tap@commit`) — what Cargo.lock calls `source` and
    #                 package-lock `resolved`. nil when the service offers no such
    #                 reference (a cask, a Steam branch tip); such a pin cannot be kept
    #                 by a re-lock and is re-resolved every time.
    # - metadata:     integration-specific extras (url:, repo:, cmake_targets:, tap:, …) plus
    #                 the install-scoping axis (env) and provenance (NEEDED_BY)
    # - dependencies: transitive dependencies discovered during fetch ([{name:, requirement:}, …])
    # - rule:         the SelectionRule the Resolver chose the version by; nil on an addressed
    #                 pin (the author chose) and on a pin the lock carried rather than resolved.
    #                 What the lock report says; not serialized to lockfile.
    # The :hash member (integrity hash) shadows Data#hash; instances are never
    # used as Hash keys, and renaming it would ripple through the lockfile
    # format. Known trade-off.
    Dependency = Data.define(:name, :integration, :group, :version, :hash, :source, :metadata, :dependencies, :rule) do # rubocop:disable Lint/DataDefineOverride
      def initialize(name:, integration:, group:, version:, hash:, metadata:, source: nil, dependencies: [], rule: nil)
        super(name:, integration:, group:, version:, hash:, source:, metadata:, dependencies:, rule:)
      end

      # Whether every re-lock must re-resolve this pin: it names a version
      # yet no source its service would return exactly that version for, so
      # the lock has nothing to hold it by. A versionless pin (a cask) has
      # nothing to keep and is not unkeepable.
      #
      # @return [Boolean]
      def unkeepable?
        !version.nil? && source.nil?
      end
    end

    # Reopened rather than defined in the Data.define block, where a
    # constant would land on the enclosing module (blocks keep the lexical
    # constant scope).
    class Dependency
      # The metadata key naming the integrations whose own manifests need
      # this pin (e.g. ["xcode"] on the xcodes formula): provenance in the
      # lock, written by the Resolver's needs walk and read by the Installer
      # as the edges it orders batches by.
      NEEDED_BY = "needed_by"

      # The metadata key naming the packages whose declared edges admitted
      # this pin (a dev-released upstream's export, a mod's dependency),
      # each as PackageId writes it: provenance in the lock, written by the
      # Resolver's walk and read by the merge as what still asks for a pin
      # no row names.
      ADMITTED_BY = "admitted_by"

      # The metadata key of a pin's targets block: the targets the pin
      # locks, keyed by name in dev's target grammar (DependencyTarget —
      # `SML-win64`, `SML-server-linux64`), each to its install facts
      # (`hash`, …). Written by the Resolver's projection for a version
      # whose publisher's variants are dev targets, read by the integration
      # that fetches them and by `dev deps path`. A publisher whose variants
      # are its own names (brew's bottle tags) keeps a `platforms` block
      # keyed by those instead.
      TARGETS = "targets"

      # The integration whose pins are environment images: where a target
      # runs, never something it consumes (Demand), and the lock's images
      # (Lockfile#images).
      IMAGE_INTEGRATION = :image

      # The integration whose pins are Homebrew casks: the one versionless
      # pin — Homebrew names no version for a cask, so the name is the
      # whole coordinate, in the lock and across a release boundary.
      CASK_INTEGRATION = :cask

      # The pin's identity in the lock: the package, in its integration's
      # universe. What a merge replaces by, what drift pairs by.
      #
      # @return [PackageId]
      def id
        PackageId.new(integration: integration, name: name)
      end

      # The scope the pin was minted under: its group, and the env
      # Scope#to_metadata projected onto it — the projection read back.
      #
      # @return [Scope]
      def scope
        Scope.new(group: group, env: metadata["env"])
      end

      # The environments holding the pin — the union over every row that
      # declares it, as the Resolver stamped it under Environment::METADATA_KEY
      # — or nil for a universal pin: a row outside every block, and every
      # pin of a lock written before placement was recorded.
      #
      # @return [Set<Environment>, nil]
      def environments
        Environment.deserialize(metadata)
      end

      # Whether an install running in +environment+ places this pin: a
      # universal pin everywhere, a held one only where held.
      #
      # @param environment [Environment] where the install runs
      # @return [Boolean]
      def held_in?(environment)
        held = environments
        held.nil? || held.include?(environment)
      end
    end
  end
end
