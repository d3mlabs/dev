#!/bin/sh
# The fixture's launcher: records the contract dev handed it — the axes,
# the stage as `dev build` left it, where it runs, the words after `--`
# each in brackets — then runs the staged program.
set -eu

args=""
for arg; do args="$args[$arg]"; done
printf 'run target=%s platform=%s config=%s stage=%s cwd=%s outer=%s args=%s\n' \
  "$DEV_TARGET" "${DEV_PLATFORM-unset}" "${DEV_CONFIG-unset}" "$DEV_STAGE" "$(pwd)" \
  "${LIFECYCLE_SEAM_OUTER-unset}" "$args" >> "${LIFECYCLE_SEAM_LOG:?}"

exec "$DEV_STAGE/bin/app"
