# typed: strict
# frozen_string_literal: true

require "digest"
require "fileutils"
require "tmpdir"
require_relative "dependency_target"
require_relative "dependency_target_selection"
require_relative "ficsit_repository"
require_relative "ficsit_target"
require_relative "integration"

module Dev
  module Deps
    # Lifecycle handler for ficsit.app mod dependencies (ficsit integration).
    #
    # Multi-arch: a single mod resolves to one or more targets (the client,
    # the Windows and Linux servers) under the pin's `targets:` block, keyed
    # in dev's target grammar (`SML-win64`, `SML-server-linux64`) with a
    # `{ "hash" }` each; SMR's own spelling of each (`Windows`,
    # `LinuxServer`) is FicsitTarget's table, read here and nowhere outside
    # the integration. The lock is universal; the install selects:
    # install_all downloads and content-caches the zips of the targets the
    # install's DependencyTargetSelection fetches — the ones for the
    # platform this environment executes and the ones the asked dev.yml
    # targets build for — verifying SHA256 against the lock, and notes the
    # targets it leaves in the lock, once per pin.
    #
    # The pin says what (mod id, version, a hash per target); where the
    # bytes are is asked of ficsit.app when they are wanted
    # (FicsitRepository#download_url), as the gh integration asks its forge
    # — the content-cache check comes first, so a cached install asks
    # nothing. A lock written before dev#835 carries a `link` beside each
    # hash; it is not read.
    #
    # A lock written before dev#837 keys the same block `platforms:` by
    # SMR's names; it still installs, with a note naming `dev deps update`.
    #
    # Extraction into a game/server Mods/ directory is a consume-time concern:
    # a mod has more than one home (the Windows PC at deploy, the Linux server's
    # Mods/ in-container at integration test), so this integration only fills the
    # home-agnostic cache. Consumers pull the right target's zip out via the
    # `dev deps path <target>` accessor (`dev deps path SML-server-linux64`).
    class FicsitIntegration < Integration
      extend T::Sig

      # The pin locks no target: resolved before targets were projected, or
      # from a version that publishes nothing.
      class MissingTargetsError < StandardError; end

      # The pin carries no `mod_id`, so nothing can be asked of ficsit.app.
      class MissingModIdError < StandardError; end
      class DownloadError < StandardError; end
      class IntegrityError < StandardError; end

      # The block a lock written before dev#837 carries instead of
      # `targets:`, keyed by SMR's target names.
      RETIRED_PLATFORMS_KEY = "platforms"

      class << self
        extend T::Sig

        # Build the content-cache key for a locked mod target. Shared with the
        # `dev deps path` accessor so consumers never reconstruct the key by
        # hand. Keyed by SMR's spelling, as every cached zip has been: a
        # relock into the `targets:` shape finds its blobs where they are.
        #
        # @param name [String] mod reference (e.g. "SML")
        # @param version [String] locked version (e.g. "3.12.0")
        # @param target [FicsitTarget] the target the zip is built for
        # @param hash [String, nil] locked integrity hash ("SHA256=…")
        # @return [String] cache key, e.g. "ficsit/SML-3.12.0-LinuxServer-<sha>.zip"
        sig do
          params(
            name: String,
            version: String,
            target: FicsitTarget,
            hash: T.nilable(String),
          ).returns(String)
        end
        def cache_key(name:, version:, target:, hash:)
          "ficsit/#{name}-#{version}-#{target}-#{strip_algo(hash)}.zip"
        end

        # Strip the "SHA256=" algorithm prefix from a locked hash.
        #
        # @param hash [String, nil]
        # @return [String]
        sig { params(hash: T.nilable(String)).returns(String) }
        def strip_algo(hash)
          hash.to_s.sub(/\ASHA256=/, "")
        end

        # The targets a ficsit pin locks, each as SMR names it, to its
        # install facts: read from the pin's `targets:` block through
        # FicsitTarget's table, or from the `platforms:` block a lock
        # written before dev#837 carries ({.retired_shape?}). Shared with
        # the `dev deps path` accessor, which answers from the same block.
        #
        # @param dep [Dependency] a locked ficsit mod
        # @return [Hash{FicsitTarget => Hash}] each target's `{ "hash" }`, in lock order
        # @raise [UnknownFicsitTargetError] if a key names no SMR target
        # @raise [DependencyTarget::NotOfDependencyError] if a `targets:` key is not the mod's
        sig { params(dep: Dependency).returns(T::Hash[FicsitTarget, T::Hash[String, T.untyped]]) }
        def locked_targets(dep)
          if (targets = dep.metadata[Dependency::TARGETS])
            targets.to_h do |name, facts|
              [FicsitTarget.of_dependency_target(DependencyTarget.parse(name, dependency: dep.name)), facts]
            end
          else
            (dep.metadata[RETIRED_PLATFORMS_KEY] || {}).to_h { |name, facts| [FicsitTarget.parse(name), facts] }
          end
        end

        # Whether the pin carries the block under its pre-dev#837 key.
        #
        # @param dep [Dependency] a locked ficsit mod
        # @return [Boolean]
        sig { params(dep: Dependency).returns(T::Boolean) }
        def retired_shape?(dep)
          !dep.metadata.key?(Dependency::TARGETS) && dep.metadata.key?(RETIRED_PLATFORMS_KEY)
        end
      end

      # @param repository [FicsitRepository] the forge the install asks each
      #   fetched target's download URL of
      # @param store [ArtifactStore, nil]
      # @param ui [Ui] what the install says its work through
      # @param target_selection [DependencyTargetSelection] which of a pin's
      #   locked targets this install fetches; every one unless the install
      #   says (Cli::LockInstaller composes the one for this machine and ask)
      sig do
        params(
          repository: FicsitRepository,
          store: T.nilable(ArtifactStore),
          ui: Ui,
          target_selection: DependencyTargetSelection,
        ).void
      end
      def initialize(repository:, store:, ui:, target_selection: DependencyTargetSelection::ALL)
        super(repository:, store:, ui:)
        @forge = repository
        @target_selection = target_selection
      end

      # @return [DependencyTargetSelection] which of a pin's locked targets this install fetches
      sig { returns(DependencyTargetSelection) }
      attr_reader :target_selection

      # Download and cache the zips of each ficsit dep's selected targets.
      #
      # @param dependencies [Array<Dependency>] ficsit deps to install
      sig { params(dependencies: T::Array[Dependency]).void }
      def install_all(dependencies)
        dependencies.each { |dep| install(dep) }
      end

      private

      # @param dep [Dependency]
      # @raise [MissingTargetsError] if the dep was resolved without targets
      sig { params(dep: Dependency).void }
      def install(dep)
        targets = self.class.locked_targets(dep)
        if targets.empty?
          raise MissingTargetsError,
            "#{dep.name}@#{dep.version} has no locked targets — run dev deps update"
        end

        note_retired_shape(dep, targets.keys) if self.class.retired_shape?(dep)
        fetched, left = targets.partition { |target, _facts| @target_selection.fetches?(target.dependency_target(dep.name), group: dep.group) }
        note_left(dep, left.map(&:first)) if left.any?
        fetched.each { |target, facts| install_target(dep, target, facts) }
      end

      # The line for the targets this install leaves in the lock: which
      # they are, and what this install fetches the pin's group for, so
      # the operator who wanted one knows to name a target that builds
      # for it.
      #
      # @param dep [Dependency]
      # @param targets [Array<FicsitTarget>] the locked targets not fetched
      sig { params(dep: Dependency, targets: T::Array[FicsitTarget]).void }
      def note_left(dep, targets)
        names = targets.map { |target| target.dependency_target(dep.name).name }
        fetched_for = @target_selection.platforms_for(dep.group).map(&:serialize).join(", ")
        @ui.note(
          "{{i}} #{dep.name}@#{dep.version}: #{names.join(", ")} left in the lock — " \
            "this install fetches targets for #{fetched_for}; `dev up --target <t>` for a target that builds for another",
        )
      end

      # The one-release note for a lock still keyed by SMR's names: it
      # installs as before, and the next relock writes dev's.
      #
      # @param dep [Dependency]
      # @param targets [Array<FicsitTarget>] what the retired block locks
      sig { params(dep: Dependency, targets: T::Array[FicsitTarget]).void }
      def note_retired_shape(dep, targets)
        renamed = targets.map { |target| target.dependency_target(dep.name).name }
        @ui.note(
          "deprecated: #{dep.name}'s pin locks its targets under `#{RETIRED_PLATFORMS_KEY}:`, keyed by ficsit.app's names — " \
            "run dev deps update to relock them under `#{Dependency::TARGETS}:` as #{renamed.join(", ")}",
        )
      end

      # @param dep [Dependency]
      # @param target [FicsitTarget] the target the zip is built for
      # @param facts [Hash] { "hash" => … }
      # @raise [MissingModIdError] if the pin carries no `mod_id` to ask by
      sig { params(dep: Dependency, target: FicsitTarget, facts: T::Hash[String, T.untyped]).void }
      def install_target(dep, target, facts)
        key = self.class.cache_key(name: dep.name, version: dep.version, target:, hash: facts["hash"])
        label = "#{dep.name}@#{dep.version} (#{target.dependency_target(dep.name)})"
        if store!.blob(key)
          @ui.note("{{v}} #{label} is cached")
          return
        end

        # A step: curl runs with the terminal.
        @ui.step("Downloading #{label}") do
          Dir.mktmpdir("dev-ficsit-fetch-") do |tmpdir|
            zip = File.join(tmpdir, "mod.zip")
            download(@forge.download_url(mod_id: mod_id(dep), version: dep.version, target:), zip)
            verify(zip, facts["hash"], label)
            File.open(zip, "rb") { |file| store!.put_blob(key, file) }
          end
        end
      end

      # The SMR mod id the pin carries, what the forge is asked by.
      #
      # @param dep [Dependency]
      # @return [String]
      # @raise [MissingModIdError]
      sig { params(dep: Dependency).returns(String) }
      def mod_id(dep)
        dep.metadata[FicsitRepository::MOD_ID] ||
          raise(MissingModIdError, "#{dep.name}@#{dep.version} carries no #{FicsitRepository::MOD_ID} — run dev deps update")
      end

      # @param link [String] absolute download URL
      # @param dest [String] destination path
      # @raise [DownloadError] if curl fails
      sig { params(link: String, dest: String).void }
      def download(link, dest)
        system("curl", "-fsSL", "-o", dest, link) ||
          raise(DownloadError, "download failed for #{link}")
      end

      # @param path [String] downloaded zip path
      # @param expected [String, nil] locked hash ("SHA256=…")
      # @param label [String] the target as the Ui names it, for the error
      # @raise [IntegrityError] if the digest does not match
      sig { params(path: String, expected: T.nilable(String), label: String).void }
      def verify(path, expected, label)
        sha = self.class.strip_algo(expected)
        return if sha.empty?

        actual = Digest::SHA256.file(path).hexdigest
        return if actual == sha

        raise IntegrityError, "SHA256 mismatch for #{label}: expected #{sha}, got #{actual}"
      end
    end
  end
end
