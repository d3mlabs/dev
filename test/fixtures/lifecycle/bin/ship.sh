#!/bin/sh
# The staging channel's protocol: records the channel script's environment
# for the archive it ships. Ships nothing anywhere.
set -eu

printf 'ship channel=%s track=%s build=%s artifact=%s sha256=%s sha=%s release=%s dirty=%s\n' \
  "$DEV_CHANNEL" "$DEV_TRACK" "$DEV_BUILD" "$DEV_ARTIFACT" "$DEV_ARCHIVE_SHA256" \
  "$DEV_SHA" "${DEV_RELEASE_VERSION-unset}" "${DEV_DIRTY-unset}" >> "${LIFECYCLE_SEAM_LOG:?}"
