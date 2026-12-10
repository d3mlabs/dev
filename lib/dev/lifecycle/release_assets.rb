# typed: strict
# frozen_string_literal: true

require "digest"
require "pathname"
require_relative "archive"
require_relative "artifact"
require_relative "manifest"
require_relative "part_list"
require_relative "release_tag"

module Dev
  module Lifecycle
    # The assets a release attaches for one artifact: the archive under its
    # release name, `<target>-<version>.<ext>`, gathered into one directory
    # the upload reads from. The archive is never copied or rewritten: the
    # asset is a hard link to the file in the store — the same bytes at no
    # cost, and its digest is the one `build-id.json` stamped. For the
    # split tar form the parts are linked under their release names and a
    # MANIFEST naming them is written beside, so what a reader downloads
    # reads as one set.
    #
    # A hard link, not a symlink, so the gathering directory can outlive
    # the slot: `release` gathers into the store's `.releases/<tag>/`,
    # where `deploy --release` looks before downloading, and the slot's
    # next packaging replaces its files (deletes, then writes) rather than
    # rewriting them, leaving the release's inode as attached. The
    # gathering directory must therefore be on the store's filesystem.
    class ReleaseAssets
      extend T::Sig

      # An archive file whose name does not start with its build's name —
      # a packager that broke the `<target>.<ext>` contract.
      class UnnamedArchiveError < RuntimeError; end

      # What one artifact contributes to a release: its `release.json`
      # entry and the files to upload, the archive first.
      class Gathered < T::Struct
        const :archive, Manifest::Release::Archive
        const :files, T::Array[Pathname]
      end

      # @param dir [Pathname] where the assets are gathered; created on first use
      sig { params(dir: Pathname).void }
      def initialize(dir:)
        @dir = dir
      end

      # Gather one artifact's assets under their release names.
      #
      # @param artifact [Artifact] as the store holds it
      # @param tag [ReleaseTag] the release the assets are named for
      # @param exports [Array<Manifest::Release::Export>] the pins the
      #   archive exports to a consumer of the release, as its entry records
      # @param carries [Manifest::Release::CarriedExports] the pins it
      #   carries for the integrations, recorded apart
      # @param deps [Array<Manifest::Release::Export>] the pins its build
      #   installs at a destination, recorded apart
      # @return [Gathered]
      # @raise [UnnamedArchiveError]
      # @raise [PartList::MalformedPartListError]
      sig do
        params(
          artifact: Artifact,
          tag: ReleaseTag,
          exports: T::Array[Manifest::Release::Export],
          carries: Manifest::Release::CarriedExports,
          deps: T::Array[Manifest::Release::Export],
        ).returns(Gathered)
      end
      def gather(artifact, tag:, exports: [], carries: Manifest::Release::CarriedExports.none, deps: [])
        @dir.mkpath
        name = asset_name(artifact.manifest.archive, artifact:, tag:)
        split = artifact.manifest.archive.end_with?(".#{Archive::Form::Tar::MANIFEST_EXTENSION}")
        files, sha256 = split ? gather_split(artifact, name, tag:) : [[link(artifact.archive, name)], artifact.manifest.archive_sha256]
        entry = Manifest::Release::Archive.new(target: artifact.target, name:, sha256:, build_id: artifact.manifest.build_id, exports:, carries:, deps:)
        Gathered.new(archive: entry, files:)
      end

      private

      # The release name of one of an artifact's files: the version after
      # the build's name, the extension kept.
      #
      # @param file_name [String] `<target>.<ext>`
      # @param artifact [Artifact]
      # @param tag [ReleaseTag]
      # @return [String] `<target>-<version>.<ext>`
      # @raise [UnnamedArchiveError]
      sig { params(file_name: String, artifact: Artifact, tag: ReleaseTag).returns(String) }
      def asset_name(file_name, artifact:, tag:)
        prefix = "#{artifact.name}."
        unless file_name.start_with?(prefix) && file_name.length > prefix.length
          raise UnnamedArchiveError,
            "#{artifact.dir}: the archive '#{file_name}' is not named for its build ('#{prefix}<ext>'); package it again"
        end

        "#{artifact.name}-#{tag.version}.#{file_name.delete_prefix(prefix)}"
      end

      # A split archive: each part linked under its release name, and a
      # MANIFEST naming them written in the gathering directory.
      #
      # @param artifact [Artifact]
      # @param manifest_name [String] the MANIFEST's release name
      # @param tag [ReleaseTag]
      # @return [Array(Array<Pathname>, String)] the files (the MANIFEST
      #   first) and the written MANIFEST's digest
      # @raise [PartList::MalformedPartListError]
      sig { params(artifact: Artifact, manifest_name: String, tag: ReleaseTag).returns([T::Array[Pathname], String]) }
      def gather_split(artifact, manifest_name, tag:)
        listed = PartList.read(artifact.archive)
        assets = listed.parts.map { |part| link(artifact.dir / part.name, asset_name(part.name, artifact:, tag:)) }
        manifest = @dir / manifest_name
        listed.renamed { |name| asset_name(name, artifact:, tag:) }.write(manifest)
        [[manifest, *assets], Digest::SHA256.file(manifest.to_s).hexdigest]
      end

      # @param source [Pathname] a file in the store
      # @param name [String] its release name
      # @return [Pathname] the hard link in the gathering directory
      sig { params(source: Pathname, name: String).returns(Pathname) }
      def link(source, name)
        asset = @dir / name
        asset.delete if asset.symlink? || asset.file?
        asset.make_link(source.expand_path)
        asset
      end
    end
  end
end
