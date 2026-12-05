#!/bin/sh
# A project command composing `dev run` the way a project's test command
# does — `run` builds first, so the one verb is the loop — marking its own
# environment and handing `run` words a shell would split.
set -eu

export LIFECYCLE_SEAM_OUTER=test
dev run app-dev -- --fast "two words"
