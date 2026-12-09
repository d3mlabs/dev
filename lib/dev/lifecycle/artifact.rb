# typed: strict
# frozen_string_literal: true

require "pathname"
require_relative "archive"
require_relative "target"
require_relative "git_state"
require_relative "manifest"
require_relative "part_list"
require_relative "../value_equality"

module Dev
  module Lifecycle
    # One artifact in the store: the directory `package` filled for a build,
    # holding the archive and the `build-id.json` that says what it was
    # packaged from. The manifest is the truth about the directory; the
    # directory's name is only the index the Store reaches it by.
    class Artifact
      extend T::Sig
      include Dev::ValueEquality::Derived

      # @return [Pathname] the artifact's directory in the store
      sig { returns(Pathname) }
      attr_reader :dir

      sig { returns(Manifest::Artifact) }
      attr_reader :manifest

      # @param dir [Pathname]
      # @param manifest [Manifest::Artifact]
      sig { params(dir: Pathname, manifest: Manifest::Artifact).void }
      def initialize(dir:, manifest:)
        @dir = dir
        @manifest = manifest
        freeze
      end

      # @return [Target]
      sig { returns(Target) }
      def target
        @manifest.target
      end

      # @return [String] the build's fully-qualified name
      sig { returns(String) }
      def name
        @manifest.target.name
      end

      # @return [Pathname] the archive, beside the manifest
      sig { returns(Pathname) }
      def archive
        @dir / @manifest.archive
      end

      # @return [Boolean] whether the archive is a split set's MANIFEST
      sig { returns(T::Boolean) }
      def split?
        @manifest.archive.end_with?(".#{Archive::Form::Tar::MANIFEST_EXTENSION}")
      end

      # The parts of a split archive, in the MANIFEST's order; none for
      # one file.
      #
      # @return [Array<Pathname>]
      # @raise [PartList::MalformedPartListError]
      sig { returns(T::Array[Pathname]) }
      def parts
        return [] unless split?

        PartList.read(archive).parts.map { |part| @dir / part.name }
      end

      # Every file the artifact is: the archive (a split set's MANIFEST,
      # then its parts) and `build-id.json` — what a job uploads for
      # `--fetch` and what lands in the store it is fetched into.
      #
      # @return [Array<Pathname>]
      # @raise [PartList::MalformedPartListError]
      sig { returns(T::Array[Pathname]) }
      def files
        [archive, *parts, @dir / Manifest::Artifact::FILE_NAME]
      end

      # Whether the artifact is up to date with a working tree
      # (Manifest::Artifact#current?).
      #
      # @param state [GitState]
      # @return [Boolean]
      sig { params(state: GitState).returns(T::Boolean) }
      def current?(state)
        @manifest.current?(state)
      end

      # @return [Array] the members that constitute identity
      sig { override.returns(T::Array[T.anything]) }
      def equality_members
        [@dir, @manifest]
      end
    end
  end
end
