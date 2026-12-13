# typed: strict
# frozen_string_literal: true

module Dev
  module Footprint
    # A path dev expects a repo to commit, as the user knows it and as git
    # is asked about it. The two differ for a tree: a directory pattern
    # ignores the files under it, so the tree is probed through one
    # representative file — `git check-ignore` does not need the file to
    # exist. Each owner declares its committed paths beside the paths they
    # cover; Dev::Footprint collects them as the list git must *not* ignore.
    class CommittedPath < T::Struct
      extend T::Sig

      # The path as a warning names it, e.g. `.cursor/skills/learnings/**`.
      const :path, String
      # The repo-relative file `git check-ignore` is asked about — the path
      # itself for a file, a representative file under it for a tree.
      const :probe, String
    end
  end
end
