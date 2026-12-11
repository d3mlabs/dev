# typed: false
# frozen_string_literal: true

# dev's own dependency manifest. Loaded in two ways:
# - by dev itself (before every command) to read the project toolchain;
# - by EnsureBundler (for the bin/ scripts), for the bootstrap constants
#   below. Every caller activates gems first (bundler/setup or plain
#   RubyGems), so the dev/deps require chain is free to use sorbet-runtime.
#   The guard keeps re-loads idempotent.
require "dev/deps"

Dev::Deps.define do
  # The project Ruby: a brew pin from the d3mlabs tap's ruby@X.Y.Z family,
  # installed by `dev deps install` and activated in the project shadowenv.
  # No gem declarations — the hand-written Gemfile stays bundler-managed.
  ruby "4.0.6", tap: "d3mlabs/d3mlabs"

  # The ai-flow dispatcher the reusable workflows run on this repo's jobs:
  # a 1.x release, resolved through the series head `v1` — the same ref the
  # caller workflows' `uses: …@v1` resolves. A major bump edits this line
  # and both callers.
  group :build do
    gh "d3mlabs/ai-flow", "^1", assets: "ai-flow-*.zip"
  end

  # What an installed dev-core runs on: the group its target consumes
  # (`deps: [runtime, project]` in dev.yml), which `dev deploy brew` renders
  # as the formula's `depends_on` edges, from the release entry (dev#917).
  # The tool's own needs, not org choices: git and gh back clone, plan sync
  # and the dependency fetchers; shadowenv applies each project's
  # environment. The Ruby the installed dev runs on is the project pin
  # above, reached through `project` — never a `brew "ruby"` row here: that
  # formula is homebrew/core's rolling Ruby, and a manifest pinning an
  # interpreter refuses a brew row redeclaring it (dev#938).
  group :runtime do
    brew "gh"
    brew "git"
    brew "shadowenv"
  end

  # The macOS container engine dev owns: colima is the VM, and the docker
  # CLI + its buildx plugin replace the ones Docker Desktop bundled (`dev
  # up` registers the plugin and starts the VM). On Linux / WSL2 the engine
  # is the distro's dockerd + docker-ce-cli + docker-buildx-plugin, so
  # these stay out of the way there.
  host :darwin do
    group :runtime do
      brew "colima"
      brew "docker"
      brew "docker-buildx"
    end
  end

  # dev spawns `zip` and `unzip` at run time (lifecycle/archive.rb and
  # unpacker.rb, deps/egs_integration.rb). macOS ships both in the base
  # system; Ubuntu's minimal install does not.
  host :linux do
    group :runtime do
      brew "unzip"
      brew "zip"
    end
  end

  # The tooling dev's integrations shell to, one group per integration,
  # each owned and exported by the `<integration>-integration` target of
  # dev.yml and carried by dev-core. dev's lock pins them; the dev install
  # carries the pins beside its tree, and a project declaring the
  # integration receives its tooling pin as locked here (IntegrationNeeds)
  # — the version is dev's to move, in one place.
  # The CLI that downloads and installs Xcode bundles. A macOS tool for a
  # macOS toolchain: the Mac host's environment, so a Linux box that merely
  # resolves the lock never installs it.
  host :darwin do
    group :xcode do
      brew "xcodes"
    end
  end

  group :wwise do
    # The downloader that fills the SDK cache (https://github.com/d3mlabs/wwise-cli).
    brew "wwise-cli", tap: "d3mlabs/d3mlabs"
  end
end

BUNDLER_VERSION = ">= 2.1" unless defined?(BUNDLER_VERSION)
