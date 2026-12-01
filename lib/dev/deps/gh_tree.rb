# typed: strict
# frozen_string_literal: true

require_relative "artifact_store"
require_relative "integration"

module Dev
  module Deps
    # Where a gh release's tree lives: `~/.dev/gh/<owner>/<repo>/<version>`
    # (re-rooted onto the data root by the store), marked `.dev-gh-release`.
    # One statement of the placement, read by the gh integration that
    # installs a release there and by a path-bound build that is made
    # there (Lifecycle::ReleaseInstall).
    module GhTree
      MARKER_FILE = ".dev-gh-release"

      class << self
        extend T::Sig

        # The base every version of one repo's trees sits under — what a
        # listing of installed versions is keyed by.
        #
        # @param repo [String] "owner/repo"
        # @return [String]
        sig { params(repo: String).returns(String) }
        def base(repo)
          "#{Integration::TREES_ROOT}/gh/#{repo}"
        end

        # The store key of one tree.
        #
        # @param repo [String] "owner/repo"
        # @param version [String] the release tag, or the commit of a sha: pin
        # @param platform [String, nil] a Dev::Platform key for a tree a
        #   platform-keyed asset pattern placed under one; nil otherwise
        # @return [TreeKey]
        sig { params(repo: String, version: String, platform: T.nilable(String)).returns(TreeKey) }
        def key(repo:, version:, platform: nil)
          TreeKey.new(base: base(repo), version:, marker: MARKER_FILE, platform:)
        end
      end
    end
  end
end
