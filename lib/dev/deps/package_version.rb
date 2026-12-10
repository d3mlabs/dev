# typed: strict
# frozen_string_literal: true

require_relative "artifact"
require_relative "declarations"
require_relative "../value_equality"

module Dev
  module Deps
    # One available version of a package, and the facts the backing service
    # reports about it.
    #
    # Facts only: a PackageVersion never decides whether it satisfies anything
    # (that is the integration's VersionScheme) and never decides whether it is
    # the one to install (that is the Resolver). It is the unit of the universe
    # a Repository reports; the Resolver turns the chosen one into a Dependency
    # pin.
    #
    # Every optional fact is modeled as its empty form rather than nil, because
    # absence here is genuine absence: a version with no platforms has one
    # default target, a version with no artifacts is fetched by its own tool,
    # and a version whose claim is Resolved([]) affirmatively requires
    # nothing. Declared deps are a claim, not a collection — Declarations
    # keeps "requires nothing" and "the tool owns a closure dev can't see"
    # (ToolOwned) from collapsing into one empty form. See
    # docs/deps-architecture.md.
    class PackageVersion
      extend T::Sig
      include Dev::ValueEquality::Derived

      # A target names a platform the version publishes no artifact for: a
      # target stands for bytes, and the repository reported none.
      class TargetWithoutArtifactError < ArgumentError; end

      # @return [String] the version string, in the ecosystem's own vocabulary
      #   (semver, gem version, tag, commit SHA, Steam buildid)
      sig { returns(String) }
      attr_reader :version

      # @return [Array<String>] targets this version publishes; empty means the
      #   version has a single default artifact
      sig { returns(T::Array[String]) }
      attr_reader :platforms

      # @return [String, nil] integrity digest for bytes the *tool* fetches
      #   (e.g. bundler's CHECKSUMS). Recorded for audit and drift detection;
      #   enforcement belongs to the tool. nil means the ecosystem publishes
      #   none.
      sig { returns(T.nilable(String)) }
      attr_reader :digest

      # @return [String, nil] the fully qualified reference the backing
      #   service takes to return exactly this version — a commit SHA, an
      #   image digest, `name==version`, `tap@commit`. The pin the Resolver
      #   mints carries it as its `source`, which is what a later re-lock
      #   keeps the pin by. nil when the service offers no such reference
      #   (a cask, a Steam branch tip).
      sig { returns(T.nilable(String)) }
      attr_reader :source

      # @return [Hash{String => Artifact}] bytes dev can fetch, keyed by
      #   platform; empty for tool-mediated ecosystems
      sig { returns(T::Hash[String, Artifact]) }
      attr_reader :artifacts

      # @return [Hash{String => String}] the version's targets in dev's
      #   grammar (DependencyTarget#name, e.g. "SML-server-linux64"), each
      #   to the platform — an `artifacts` key, in the publisher's own
      #   spelling — it is published as. Empty when the publisher's
      #   variants are not dev targets (brew's bottle tags, a url's one
      #   file); then the pin is keyed by the publisher's names.
      sig { returns(T::Hash[String, String]) }
      attr_reader :targets

      # @return [Declarations] the version's declared-deps claim: Resolved
      #   (declarations dev can walk, normalized and integration-stamped by
      #   the reporting Repository) or ToolOwned (the ecosystem's tool owns
      #   the closure)
      sig { returns(Declarations) }
      attr_reader :declarations

      # @return [Hash{String => Object}] ecosystem-specific facts the
      #   integration needs at install time (this becomes the minted pin's
      #   metadata, before the Resolver stamps host/env)
      sig { returns(T::Hash[String, T.untyped]) }
      attr_reader :metadata

      # @param version [String] the version string
      # @param platforms [Array<String>] published targets
      # @param digest [String, nil] tool-fetched integrity digest, if published
      # @param source [String, nil] the service's exact reference for this
      #   version, if it offers one
      # @param artifacts [Hash{String => Artifact}] dev-fetchable bytes by platform
      # @param targets [Hash{String => String}] dev target name → the
      #   platform it is published as; each platform must be an `artifacts` key
      # @param declarations [Declarations] declared-deps claim; defaults to
      #   the affirmative Resolved([]) — ToolOwned must be stated explicitly
      # @param metadata [Hash{String => Object}] ecosystem-specific install facts
      # @raise [TargetWithoutArtifactError] if a target names a platform the version publishes no artifact for
      sig do
        params(
          version: String,
          platforms: T::Array[String],
          digest: T.nilable(String),
          source: T.nilable(String),
          artifacts: T::Hash[String, Artifact],
          targets: T::Hash[String, String],
          declarations: Declarations,
          metadata: T::Hash[String, T.untyped],
        ).void
      end
      def initialize(version:, platforms: [], digest: nil, source: nil, artifacts: {}, targets: {},
                     declarations: Declarations::Resolved.new([]), metadata: {})
        unpublished = targets.reject { |_, platform| artifacts.key?(platform) }
        unless unpublished.empty?
          raise TargetWithoutArtifactError,
            "#{version}: #{unpublished.map { |target, platform| "#{target} (#{platform})" }.join(", ")} " \
              "name no published artifact (artifacts: #{artifacts.keys.join(", ")})"
        end

        @version = version
        @platforms = T.let(platforms.dup.freeze, T::Array[String])
        @digest = digest
        @source = source
        @artifacts = T.let(artifacts.dup.freeze, T::Hash[String, Artifact])
        @targets = T.let(targets.dup.freeze, T::Hash[String, String])
        @declarations = declarations
        @metadata = T.let(metadata.dup.freeze, T::Hash[String, T.untyped])
        freeze
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [version, platforms, digest, source, artifacts, targets, declarations, metadata]
      end

      class << self
        extend T::Sig

        # The version a carried pin is minted from — one a lock holds
        # (dev's own, for an integration's tooling; an upstream's, in the
        # exports of its release) rather than a universe reports: its
        # version, source, integrity and the integration's facts, with no
        # artifacts to project (the pin's metadata already holds the
        # install facts) and its closure the tool's or the upstream's, not
        # walked here.
        #
        # @param version [String]
        # @param digest [String, nil] the pin's integrity digest
        # @param source [String, nil] the service's exact reference for the version
        # @param metadata [Hash{String => Object}] the pin's facts, less what the consumer's walk restates
        # @return [PackageVersion]
        sig do
          params(version: String, digest: T.nilable(String), source: T.nilable(String), metadata: T::Hash[String, T.untyped])
            .returns(PackageVersion)
        end
        def carried(version:, digest:, source:, metadata:)
          new(version:, digest:, source:, metadata:, declarations: Declarations::ToolOwned.new)
        end
      end
    end
  end
end
