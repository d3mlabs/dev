#!/bin/sh
# The fixture's one builder, shared by every target: records the contract
# dev handed it — the axes, where it runs, what the stage held on entry —
# then lays out the stage its target's packager expects. Fails with a
# status of its own when LIFECYCLE_SEAM_FAIL names its target.
set -eu

printf 'build target=%s platform=%s config=%s cwd=%s stage_entries=%s outer=%s\n' \
  "$DEV_TARGET" "${DEV_PLATFORM-unset}" "${DEV_CONFIG-unset}" "$(pwd)" \
  "$(ls -A "$DEV_STAGE" | wc -l | tr -d ' ')" "${LIFECYCLE_SEAM_OUTER-unset}" >> "${LIFECYCLE_SEAM_LOG:?}"

if [ "${LIFECYCLE_SEAM_FAIL-}" = "$DEV_TARGET" ]; then
  echo "build.sh: failing $DEV_TARGET on request" >&2
  exit 7
fi

case "$DEV_TARGET" in
  app)
    # A tree with a mode, a directory and a symlink for the archive to keep.
    mkdir -p "$DEV_STAGE/bin" "$DEV_STAGE/share"
    printf '#!/bin/sh\necho app %s\n' "$DEV_CONFIG" > "$DEV_STAGE/bin/app"
    chmod 755 "$DEV_STAGE/bin/app"
    cp README.md "$DEV_STAGE/share/README.md"
    ln -s bin/app "$DEV_STAGE/app"
    ;;
  big)
    # Incompressible bytes well over the 1KiB split, so the tar form cuts parts.
    head -c 4096 /dev/urandom > "$DEV_STAGE/blob.bin"
    ;;
  bundle)
    # The one file as-is adopts, with a compound extension to keep.
    printf 'bundle\n' | gzip -c > "$DEV_STAGE/bundle-1.0.tar.gz"
    ;;
  tool)
    printf 'tool\n' > "$DEV_STAGE/tool.txt"
    ;;
  probe)
    printf 'probe\n' > "$DEV_STAGE/probe.txt"
    ;;
  *)
    echo "build.sh: unknown target $DEV_TARGET" >&2
    exit 2
    ;;
esac
