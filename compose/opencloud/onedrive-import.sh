#!/bin/sh
# Temporary, until OneDrive is cancelled: one-way copy of jarle's OneDrive
# into his OpenCloud personal space. Source is the nightly OneDrive copy
# (compose/backup/onedrive.sh, 02:00). Ofelia runs it at 04:00 in the
# onedrive-import container.
#
#   - photo folders are skipped (they are in Immich)
#   - new and changed files are copied; --update never overwrites a file
#     that is newer in OpenCloud
#   - nothing is deleted in OpenCloud
set -eu
SRC=/source
log() { echo "[onedrive-import $(date -u +%FT%TZ)] $*"; }

LOCK=/tmp/onedrive-import.lock
mkdir "$LOCK" 2>/dev/null || { log "already running, skipping"; exit 0; }
trap 'rm -rf "$LOCK"' EXIT

grep -q " $SRC nfs" /proc/mounts || { log "ERROR: $SRC is not the NFS share"; exit 1; }
[ -d "$SRC/Documents" ] || { log "ERROR: $SRC looks empty"; exit 1; }

log "starting"
rclone copy "$SRC" oc: \
  --update \
  --exclude "/Bilder/**" \
  --exclude "/SkyDrive camera roll/**" \
  --exclude "/Videoer/**" \
  --log-level INFO \
  --stats 0
log "done"
