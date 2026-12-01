# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/deps/artifact_store"
require "dev/deps/local_store"
require_relative "forge_repository"
require_relative "git"
require_relative "project_version"
require_relative "release_install"
require_relative "release_tag"

module Dev
  module Lifecycle
    # The installs of this checkout's releases — what a path-bound build is
    # bound to. The repository is the checkout's, read once; the version
    # is read at each call, since `release` bumps `VERSION` and then
    # packages, and the build must be bound to the version it is released
    # under.
    class ReleaseInstalls
      extend T::Sig

      # The checkout keeps no `VERSION`: the release a path-bound build
      # would install as has no version to be placed under.
      class NoVersionError < RuntimeError; end

      # @param project_root [Pathname] the checkout
      # @param git [Git] over the checkout
      # @param store [Deps::ArtifactStore] the data root's (tests use a tmpdir)
      sig { params(project_root: Pathname, git: Git, store: Deps::ArtifactStore).void }
      def initialize(project_root:, git: Git.new(root: project_root), store: Deps::LocalStore.new)
        @project_root = project_root
        @git = git
        @store = store
        @repository = T.let(nil, T.nilable(ForgeRepository))
      end

      # The install of the release the checkout's `VERSION` names.
      #
      # @return [ReleaseInstall]
      # @raise [NoVersionError]
      # @raise [ForgeRepository::NoOriginError]
      # @raise [ForgeRepository::NotOnTheForgeError]
      sig { returns(ReleaseInstall) }
      def current
        version = ProjectVersion.declared(@project_root)
        unless version
          raise NoVersionError,
            "a path-bound build is made where #{ReleaseTag::PREFIX}<#{ProjectVersion::FILE_NAME}> installs, and " \
              "#{@project_root} has no #{ProjectVersion::FILE_NAME} file"
        end

        ReleaseInstall.new(repository:, tag: ReleaseTag.new(version), store: @store)
      end

      private

      # @return [ForgeRepository] the checkout's, read once
      sig { returns(ForgeRepository) }
      def repository
        @repository ||= ForgeRepository.of(git: @git)
      end
    end
  end
end
