#!/bin/sh
# The fixture's launcher: records the contract dev handed it — the axes,
# the stage as `dev build` left it, where it runs, the words after `--`
# each in brackets — then runs the staged program. Fails with a status of
# its own when LIFECYCLE_SEAM_FAIL names its target.
set -eu

args=""
for arg; do args="$args[$arg]"; done
printf 'run target=%s platform=%s config=%s stage=%s cwd=%s outer=%s args=%s\n' \
  "$DEV_TARGET" "${DEV_PLATFORM-unset}" "${DEV_CONFIG-unset}" "$DEV_STAGE" "$(pwd)" \
  "${LIFECYCLE_SEAM_OUTER-unset}" "$args" >> "${LIFECYCLE_SEAM_LOG:?}"

if [ "${LIFECYCLE_SEAM_FAIL-}" = "$DEV_TARGET" ]; then
  echo "run.sh: failing $DEV_TARGET on request" >&2
  exit 9
fi

exec "$DEV_STAGE/bin/app"
