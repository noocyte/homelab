#!/bin/sh
set -eu
DATE="$(date +%F)"
log() { echo "[backup $(date -Iseconds)] $*"; }

# Only one run at a time (nightly job vs. a manual run). The lock is a
# directory holding the PID; a stale lock (dead PID) is taken over.
LOCK=/tmp/backup.lock
if ! mkdir "$LOCK" 2>/dev/null; then
  if kill -0 "$(cat "$LOCK/pid" 2>/dev/null)" 2>/dev/null; then
    log "another run is in progress (pid $(cat "$LOCK/pid")), skipping"
    exit 0
  fi
  log "removing stale lock"
  rm -rf "$LOCK"
  mkdir "$LOCK"
fi
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT

log "starting"
FAILED=""
# backup-status.sh reads these: offsite-<folder> = time of the last good sync.
mkdir -p /config/status
ok() { date +%s > "/config/status/offsite-$1"; }

# Immich: ship originals + DB dump, skip regenerable derivatives
log "syncing immich"
rclone sync /sources/immich jottacrypt:immich \
  --exclude '/thumbs/**' \
  --exclude '/encoded-video/**' \
  --backup-dir "jottacrypt:archive/immich/$DATE" \
  --log-level INFO && ok immich || { log "ERROR: immich failed"; FAILED="$FAILED immich"; }

# Everything else: each service writes its own backups to the ZFS share,
# one folder each (see compose.yaml). Mirror each folder. Files the mirror
# would delete or overwrite on Jotta are moved to history/<date>/<folder>
# instead, so a night that copies damaged backups (encrypted, wiped) doesn't
# destroy the good copies. history/ is pruned after HISTORY_DAYS (below).
B=/sources/backups
if ! [ -d "$B/teslamate" ]; then
  # Never mirror an empty/unmounted share: rclone sync would delete the
  # off-site copies.
  log "WARNING: $B not mounted, skipping everything but immich"
else
  for d in komodo teslamate trip-planner pocket-id opencloud victoriametrics homeassistant homeassistant-cabin proxmox onedrive crafty arr-stack; do
    if [ -n "$(ls -A "$B/$d" 2>/dev/null)" ]; then
      log "syncing $d"
      rclone sync "$B/$d" "jottacrypt:$d" \
        --backup-dir "jottacrypt:history/$DATE/$d" \
        --exclude '*.partial' --exclude '*.partial/**' \
        --exclude '*.dat' --exclude '*.tmp/**' \
        --log-level INFO && ok "$d" || { log "ERROR: $d failed"; FAILED="$FAILED $d"; }
    else
      log "WARNING: $B/$d is empty or missing, skipping"
    fi
  done
fi

# OpenCloud's files: tonight's ZFS snapshot of storage/cloud (taken at 02:20
# while OpenCloud was stopped, compose/opencloud/backup.sh), not the live
# folder. Plain files, encrypted; changed/deleted files are kept forever in
# archive/cloud/<date> (never pruned). OpenCloud's metadata lives in extended
# attributes, which Jotta doesn't keep: off-site is files only.
# Skipped (and reported) when the share isn't mounted or tonight's snapshot
# is missing, so the Jotta copy is never wiped or fed stale data.
SNAP="/sources/cloud/.zfs/snapshot/$DATE"
if grep -q " /sources/cloud nfs" /proc/mounts && [ -d "$SNAP/users" ]; then
  log "syncing opencloud files from snapshot $DATE"
  rclone sync "$SNAP" jottacrypt:cloud \
    --backup-dir "jottacrypt:archive/cloud/$DATE" \
    --log-level INFO && ok cloud || { log "ERROR: opencloud files failed"; FAILED="$FAILED cloud"; }
else
  log "WARNING: /sources/cloud not mounted or no snapshot $DATE, skipping opencloud files"
  FAILED="$FAILED cloud"
fi

# Personal archive (old NAS: KNX project, code, configs). Unlike the
# service folders there's no history here, so changed/deleted files are
# kept in archive/personal-archive/<date> on Jotta.
if grep -q " /sources/archive nfs" /proc/mounts && [ -n "$(ls -A /sources/archive 2>/dev/null)" ]; then
  log "syncing personal archive"
  rclone sync /sources/archive jottacrypt:personal-archive \
    --backup-dir "jottacrypt:archive/personal-archive/$DATE" \
    --log-level INFO && ok personal-archive || { log "ERROR: personal archive failed"; FAILED="$FAILED personal-archive"; }
else
  log "WARNING: /sources/archive not mounted or empty, skipping personal archive"
fi

# Prune history/: delete date folders older than HISTORY_DAYS. Only names
# that are dates are considered; archive/ (kept forever) is never touched.
HISTORY_DAYS=30
CUTOFF="$(date -d "@$(( $(date +%s) - HISTORY_DAYS * 86400 ))" +%Y%m%d)"
if DIRS="$(rclone lsf --dirs-only jottacrypt:history 2>/dev/null)"; then
  for n in $DIRS; do
    n="${n%/}"
    case "$n" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
      *) continue ;;
    esac
    if [ "$(echo "$n" | tr -d -)" -lt "$CUTOFF" ]; then
      log "pruning history/$n"
      rclone purge "jottacrypt:history/$n" --log-level INFO || log "WARNING: pruning history/$n failed"
    fi
  done
else
  log "history/ not listed (none yet?), nothing to prune"
fi

[ -z "$FAILED" ] || { log "failed:$FAILED"; exit 1; }
log "done"
