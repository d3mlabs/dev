# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "tap_name"
require_relative "repo_slug"
require_relative "git_remote"
require_relative "url"
require_relative "image_ref"
require_relative "steam_branch"

module Dev
  module Deps
    # Where a declaration's universe lives within its channel, for the
    # channels that have more than one universe: a brew tap, a GitHub
    # repository, a git remote, a download URL, an image floor, a Steam
    # app's branch. Registry-backed channels (bundler, pip, luarocks,
    # ficsit) have one universe, so a declaration there has no coordinate.
    #
    # Each kind is its own value class with the fields its channel reads.
    # Nothing generic reads a coordinate: the DSL constructs one from a
    # row's arguments, PackageAddress carries it to the repository seam, and
    # the one repository that serves the channel casts it to its kind in
    # `find` and rebuilds it from a pin's metadata in `address_of`. The one
    # exception is the wire form PackageAddress writes into `release.json`
    # for an exported pin and reads back on the consuming side, keyed by
    # kind — so a coordinate crosses the release boundary whole.
    Coordinate = T.type_alias { T.any(TapName, RepoSlug, GitRemote, Url, ImageRef, SteamBranch) }
  end
end
