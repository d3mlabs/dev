#!/bin/sh
# Install dev-core at an exact version inside a dev-managed build container.
#
# Run by the host's dev (Dev::ContainerDevProvisioner) through `docker exec`
# when the container's `dev version` differs from the host's — never by
# hand, never at image build. The tap only ever carries the latest formula,
# so the exact version comes from the tap's history: the commit whose
# Formula/dev-core.rb points at the release's dev-core-<version>.zip (the
# asset `dev deploy brew` writes) is checked out and installed from. Linuxbrew lives in the container's own prefix
# volume: a container whose image carries no brew — the base image is OS
# + Wine + user — gets Homebrew installed there first, once per volume; an
# image that still bakes Linuxbrew in (bin/docker-install-build-deps.sh)
# finds it and skips the bootstrap. Either way a container whose formulae
# are already in place installs one formula here.
#
# Usage: sh provision-dev.sh <version>
set -eu

version="$1"
if [ -z "$version" ]; then
  echo "dev: provision-dev.sh: a version is required" >&2
  exit 2
fi

export PATH="/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin:$PATH"
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_ENV_HINTS=1

# Homebrew's Linux build sandbox (Bubblewrap) needs unprivileged user
# namespaces, which a container does not grant; the container is the
# isolation, so the redundant sandbox is off for any from-source build.
export HOMEBREW_NO_SANDBOX_LINUX=1

# Homebrew >= 7.0.11 refuses to read or write its trust store when
# ~/.homebrew, or a trust.json already in it, is group- or world-writable —
# and trust is evaluated by `brew trust`, `brew tap` and `brew install`
# alike, so one such dir fails the whole provision. Older brews created the
# dir with the caller's umask (a 002 umask leaves it at 775);
# nothing else in dev sets the mode. Hardened before the first brew call,
# owner-only bits removed, so a 700/755 dir is untouched. Entries are
# iterated with an existence check because an empty dir leaves the glob
# unexpanded.
trust_store="$HOME/.homebrew"
mkdir -p "$trust_store"
chmod g-w,o-w "$trust_store"
for trust_store_entry in "$trust_store"/*; do
  if [ -e "$trust_store_entry" ]; then
    chmod g-w,o-w "$trust_store_entry"
  fi
done

if ! command -v brew >/dev/null 2>&1; then
  echo "dev: no brew in this container — installing Linuxbrew into /home/linuxbrew/.linuxbrew" >&2
  # The installer wants its prefix to exist and be writable by the user
  # running it (the image's user owns the volume) and refuses root. Pinned
  # to a Homebrew/install commit rather than HEAD, the same pin as the image
  # bootstrap: this pipes third-party code to bash, and HEAD is a mutable
  # ref an upstream compromise could repoint. Bump deliberately;
  # a stale pin still installs current Homebrew.
  NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/24173182915f24bdd52a22fd073e421953b2a252/install.sh)"
fi

tap_dir="$(brew --repo d3mlabs/d3mlabs)"
# Trust on every provision, before the tap: current brew evaluates a tap's
# formulae at tap time and at install time, and refuses an untrusted one
# outright — a volume tapped before brew had a trust policy is refused
# `ruby@4.0.6` from it when dev-core installs. Idempotent; `|| true` keeps
# older brews (no trust subcommand, no policy) working.
brew trust d3mlabs/d3mlabs || true
if [ ! -d "$tap_dir/.git" ]; then
  brew tap --quiet d3mlabs/d3mlabs
fi

# The tap may be owned by another user than the one exec'ing (root over a
# linuxbrew-owned prefix); git refuses such repos without this.
git_tap() {
  git -c safe.directory='*' -C "$tap_dir" "$@"
}

git_tap fetch --quiet origin

asset="dev-core-${version}.zip"
sha=""
for candidate in $(git_tap log --all --format=%H -S"$asset" -- Formula/dev-core.rb); do
  if git_tap show "$candidate:Formula/dev-core.rb" | grep -q "$asset"; then
    sha="$candidate"
    break
  fi
done
if [ -z "$sha" ]; then
  echo "dev: the d3mlabs/d3mlabs tap has no dev-core formula for ${version}" >&2
  exit 1
fi

git_tap checkout --quiet "$sha"

# reinstall, not uninstall + install: brew autoremoves a formula's
# dependencies when the formula goes (gh, git, go, perl, ruby,
# shadowenv, … — ~30 bottles for dev-core), then install pours them all
# back. reinstall swaps dev-core for the checked-out formula's version and
# leaves the dependency kegs in place. It handles a downgrade too, which
# upgrade would refuse.
if brew list --versions dev-core >/dev/null 2>&1; then
  brew reinstall --quiet d3mlabs/d3mlabs/dev-core
else
  brew install --quiet d3mlabs/d3mlabs/dev-core
fi

installed="$(dev version)"
if [ "$installed" != "$version" ]; then
  echo "dev: installed dev-core reports ${installed}, expected ${version}" >&2
  exit 1
fi
