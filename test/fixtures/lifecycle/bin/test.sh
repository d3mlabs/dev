#!/bin/sh
# A project command composing the two verbs the way a project's test
# command does — `run` never builds, so the loop spells both — marking its
# own environment and handing `run` words a shell would split.
set -eu

export LIFECYCLE_SEAM_OUTER=test
dev build app-dev && dev run app-dev -- --fast "two words"
