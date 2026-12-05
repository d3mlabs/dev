# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require_relative "../data_root"
require_relative "artifact"
require_relative "target"
require_relative "channel"
require_relative "manifest"
require_relative "release_tag"
require_relative "target_declaration"

module Dev
  module Lifecycle
    # The artifact store of one project: `<data root>/artifacts/<project>/
    # <target>/{<archive>, build-id.json, stage/}`, one directory per
    # build, overwritten in place, the manifest authoritative. Under the
    # data root rather than the checkout, so one host serves several
    # checkouts of a project. Keyed by the project's dev.yml `name`.
    #
    # The store reads only the builds the project declares. A directory
    # without a manifest is not an artifact; a directory for a build no
    # target declares is an orphan (`#orphans`) `dev cache gc` reclaims; a
    # directory whose manifest names another build is corrupt and an error.
    #
    # Beside the builds, `.<channel>/` is a publisher's scratch, where a
    # channel unpacks or wraps the read-only archives; the store hands out
    # the path and reads nothing in it. `.releases/<tag>/` holds a release's
    # assets as the forge has them — `release.json` and the archives under
    # their release names — linked there by `release` as it attaches them
    # and downloaded there, verified, by `deploy --release`, so a release
    # fanned out over several channels crosses the wire at most once. No
    # channel may be named `releases`.
    #
    # Enumeration and removal go through the store (`#orphans`,
    # `#release_dirs`, `#remove`), so the policy over what to reclaim
    # (StoreGc) never walks the layout itself.
    class Store
      extend T::Sig

      ARTIFACTS_DIR = "artifacts"
      STAGE_DIR = "stage"
      SCRATCH_PREFIX = "."
      RELEASES_DIR = "releases"

      # An artifact directory whose `build-id.json` is of a different build
      # than the directory is named for.
      class MisnamedArtifactError < RuntimeError; end

      # A directory handed to `#remove` that is not inside this project's
      # store: the store removes only what it placed.
      class OutsideStoreError < ArgumentError; end

      # @return [Pathname] this project's root in the store
      sig { returns(Pathname) }
      attr_reader :root

      # @param project_name [String] dev.yml `name`
      # @param targets [Array<TargetDeclaration>] the project's declared targets
      # @param data_root [String] (tests use a tmpdir)
      sig { params(project_name: String, targets: T::Array[TargetDeclaration], data_root: String).void }
      def initialize(project_name:, targets:, data_root: Dev::DataRoot.path)
        @targets = targets
        @root = T.let(Pathname(data_root) / ARTIFACTS_DIR / project_name, Pathname)
      end

      # Where a build's artifact is — or would be.
      #
      # @param target [Target]
      # @return [Pathname]
      sig { params(target: Target).returns(Pathname) }
      def dir(target)
        @root / target.name
      end

      # Where a build's stage goes: the directory the builder writes
      # (`DEV_STAGE`) and the packager reads, inside the artifact directory
      # so one build's state is reclaimed as one. A store an earlier dev
      # wrote has it at `install/`, which nothing reads now.
      #
      # @param target [Target]
      # @return [Pathname]
      sig { params(target: Target).returns(Pathname) }
      def stage_dir(target)
        dir(target) / STAGE_DIR
      end

      # The archive's path without its extension — what the packager is
      # handed (`DEV_ARTIFACT`) and appends its format's extension to.
      #
      # @param target [Target]
      # @return [Pathname]
      sig { params(target: Target).returns(Pathname) }
      def archive_stem(target)
        dir(target) / target.name
      end

      # A channel's scratch directory — handed to its publisher at deploy,
      # which creates it when it needs it.
      #
      # @param channel [Channel]
      # @return [Pathname]
      sig { params(channel: Channel).returns(Pathname) }
      def scratch(channel)
        @root / "#{SCRATCH_PREFIX}#{channel.name}"
      end

      # Where a release's assets — `release.json` and the archives under
      # their release names — are kept, or would be: `release` links them
      # here as it attaches them, `deploy --release` downloads them here.
      #
      # @param tag [ReleaseTag]
      # @return [Pathname]
      sig { params(tag: ReleaseTag).returns(Pathname) }
      def release_dir(tag)
        releases_dir / tag.name
      end

      # The parent of every release's directory.
      #
      # @return [Pathname]
      sig { returns(Pathname) }
      def releases_dir
        @root / "#{SCRATCH_PREFIX}#{RELEASES_DIR}"
      end

      # Every release's directory, however it was filled: what `dev cache
      # gc` thins to the newest few.
      #
      # @return [Array<Pathname>] sorted by name
      sig { returns(T::Array[Pathname]) }
      def release_dirs
        subdirectories(releases_dir)
      end

      # The build directories no declared target accounts for: a target
      # renamed or removed since they were packaged, which `dev cache gc`
      # reclaims. A dot-directory (a scratch, the releases) is not a build
      # and so never an orphan.
      #
      # @return [Array<Pathname>] sorted by name
      sig { returns(T::Array[Pathname]) }
      def orphans
        declared = @targets.flat_map(&:targets).map(&:name)
        subdirectories(@root).reject do |directory|
          name = directory.basename.to_s
          name.start_with?(SCRATCH_PREFIX) || declared.include?(name)
        end
      end

      # Remove one of the store's directories whole — a build's (stage,
      # archive and manifest together), an orphan's, a release's.
      #
      # @param directory [Pathname] strictly inside this project's store
      # @return [void]
      # @raise [OutsideStoreError]
      sig { params(directory: Pathname).void }
      def remove(directory)
        unless directory.expand_path.to_s.start_with?("#{@root.expand_path}/")
          raise OutsideStoreError, "#{directory} is not inside the store at #{@root}; the store removes only what it placed"
        end

        FileUtils.rm_rf(directory)
      end

      # The stamped artifact of a build, or nil when none has been packaged
      # (or one was started and never stamped).
      #
      # @param target [Target]
      # @return [Artifact, nil]
      # @raise [MisnamedArtifactError]
      # @raise [Manifest::MalformedManifestError]
      sig { params(target: Target).returns(T.nilable(Artifact)) }
      def artifact(target)
        directory = dir(target)
        return nil unless (directory / Manifest::Artifact::FILE_NAME).file?

        manifest = Manifest::Artifact.read(directory, targets: @targets)
        unless manifest.target == target
          raise MisnamedArtifactError,
            "#{directory} is named for #{target} but its #{Manifest::Artifact::FILE_NAME} says #{manifest.target}; " \
              "remove the directory and package again"
        end

        Artifact.new(dir: directory, manifest:)
      end

      # Every stamped artifact of a declared build, in target declaration
      # order.
      #
      # @return [Array<Artifact>]
      # @raise [MisnamedArtifactError]
      # @raise [Manifest::MalformedManifestError]
      sig { returns(T::Array[Artifact]) }
      def artifacts
        @targets.flat_map(&:targets).filter_map { |target| artifact(target) }
      end

      # Stamp a build's directory with its manifest — the last step of
      # `package`, after the archive is in place, so a directory without one
      # reads as unpackaged.
      #
      # @param manifest [Manifest::Artifact]
      # @return [Artifact] the stamped artifact
      sig { params(manifest: Manifest::Artifact).returns(Artifact) }
      def stamp(manifest)
        directory = dir(manifest.target)
        directory.mkpath
        manifest.write(directory)
        Artifact.new(dir: directory, manifest:)
      end

      private

      # @param parent [Pathname]
      # @return [Array<Pathname>] the directories directly under it, sorted
      #   by name; none when it does not exist
      sig { params(parent: Pathname).returns(T::Array[Pathname]) }
      def subdirectories(parent)
        return [] unless parent.directory?

        parent.children.select(&:directory?).sort
      end
    end
  end
end
