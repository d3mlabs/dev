# typed: strict
# frozen_string_literal: true

require "pathname"
require "dev/deps/artifact_store"
require "dev/deps/gh_tree"
require "dev/deps/local_store"
require_relative "forge_repository"
require_relative "release_tag"

module Dev
  module Lifecycle
    # Where one release of this project installs, on this host and on
    # every consumer's: the gh integration's tree for the checkout's forge
    # repository at the release's tag (Deps::GhTree), under the data root.
    #
    # A path-bound target's build is made here: `bind!` links the path to
    # the build's stage before the builder runs, so what the toolchain
    # records is the path a consumer's `dev up` extracts the release to.
    # The link is dev's own and never a tree — it carries no marker, so
    # `dev deps path` and `dev up` on this host see no install — and the
    # gh integration replaces it when it installs the release here.
    class ReleaseInstall
      extend T::Sig

      # The release is installed on this host: a release is never rebuilt.
      class InstalledHereError < RuntimeError; end

      # A tree at the path that dev did not install.
      class OccupiedError < RuntimeError; end

      # @param repository [ForgeRepository] the checkout's
      # @param tag [ReleaseTag] the release being built
      # @param store [Deps::ArtifactStore] the data root's (tests use a tmpdir)
      sig { params(repository: ForgeRepository, tag: ReleaseTag, store: Deps::ArtifactStore).void }
      def initialize(repository:, tag:, store: Deps::LocalStore.new)
        @repository = repository
        @tag = tag
        @store = store
        @key = T.let(Deps::GhTree.key(repo: repository.slug, version: tag.name), Deps::TreeKey)
      end

      # @return [Pathname] `<data root>/gh/<owner>/<repo>/<tag>`
      sig { returns(Pathname) }
      def path
        @store.tree_path(@key)
      end

      # Link the path to a build's stage, so the build is made at the
      # path. A previous link is replaced; a tree is never touched.
      #
      # @param stage [Pathname] the build's stage in the store
      # @return [void]
      # @raise [InstalledHereError] the release is installed here
      # @raise [OccupiedError] something else is at the path
      sig { params(stage: Pathname).void }
      def bind!(stage)
        if path.symlink?
          path.unlink
        elsif path.exist?
          raise InstalledHereError, "#{@tag} is installed at #{path} — a release is never rebuilt; bump VERSION" if @store.tree(@key)

          raise OccupiedError, "#{path} holds a tree dev did not install — move it aside before building here"
        end

        path.dirname.mkpath
        File.symlink(stage.to_s, path.to_s)
      end

      sig { returns(String) }
      def to_s
        path.to_s
      end
    end
  end
end
