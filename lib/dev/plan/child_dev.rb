# typed: strict
# frozen_string_literal: true

module Dev
  module Plan
    # How a plan verb spawns another dev: this dev's own `bin/dev` — the
    # checkout's when the driver runs from dev's checkout, the installed
    # tree's otherwise (lib/dev/plan/ → the repo or libexec root), never
    # whatever `dev` PATH finds first: an installed release may predate the
    # verb, and a checkout without one installed has no `dev` on PATH at
    # all — and the one environment scrub every such spawn applies: the
    # record the harness's shadowenv left on this process, removed so the
    # child in another tree activates its own. The executor's child pass
    # and the pass's `dev up` in its worktree both derive from here, so
    # the two cannot drift (plans#104; the harness-env-scrub learning).
    module ChildDev
      # @return [Array<String>] the dev command a child runs as
      OWN_DEV = T.let([File.expand_path(File.join(T.must(__dir__), "..", "..", "..", "bin", "dev"))].freeze, T::Array[String])
      # The env the harness marks a spawned dev with.
      SHADOWENV_RECORD_ENV = "__shadowenv_data"
      # @return [Hash{String => nil}] the env a child is spawned with, on
      #   top of this process's: the harness's record removed
      SCRUBBED_ENV = T.let({ SHADOWENV_RECORD_ENV => nil }.freeze, T::Hash[String, T.nilable(String)])
    end
  end
end
