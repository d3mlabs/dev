#!/bin/sh
# The tool target's packager: records what it was handed and writes a
# gzipped tar of the stage at $DEV_ARTIFACT plus its own extension.
set -eu

printf 'pack target=%s stage=%s artifact=%s cwd=%s\n' \
  "$DEV_TARGET" "$DEV_STAGE" "$DEV_ARTIFACT" "$(pwd)" >> "${LIFECYCLE_SEAM_LOG:?}"

tar -C "$DEV_STAGE" -czf "$DEV_ARTIFACT.tar.gz" .
