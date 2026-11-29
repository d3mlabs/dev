#!/bin/sh
# A project command composing a lifecycle verb, the way a project's test
# command builds what it tests: marks its own environment, then calls dev
# build as a script would.
set -eu

export LIFECYCLE_SEAM_OUTER=check
dev build app-dev
