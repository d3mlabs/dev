# typed: strict
# frozen_string_literal: true

module Dev
  module Deps
    # What dependencies.rb says is wrong: the base of every error the DSL
    # raises while a manifest is evaluated, and of the two about the file
    # itself (Deps::ManifestNotFoundError, Deps::UndefinedManifestError). A
    # RuntimeError, so the CLI boundary (Cli::Runner#exit_for) prints the
    # message under `dev:` and exits 1 — the author's mistake, not a dev bug
    # with a backtrace — as dev.yml's loader errors already do.
    class ManifestError < RuntimeError; end
  end
end
