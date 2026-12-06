#!/bin/sh
# Nightly local backup of OpenCloud (Ofelia, opencloud-backup container,
# 02:20). OpenCloud's backup guide requires the files and the state to be
# taken together while it is stopped, so:
#
#   1. stop the opencloud container (about a minute in all)
#   2. ZFS snapshot storage/cloud@<date> on pve, over SSH with a key that
#      can only run /usr/local/sbin/cloud-snapshot (14 days kept there)
#   3. /srv/opencloud (config + state) → /backups/opencloud-<date>.tar.gz
#      (= /mnt/backups/opencloud, 14 days kept)
#   4. start opencloud again (also if a step failed)
#
# The backup stack then sends the snapshot's files and this folder to Jotta
# at 03:00. Restore: README → "Files (OpenCloud)".
#
# The tarball is named after the snapshot pve reports, so a restore always
# finds the matching pair. This image has no time zone data: its clock and
# the log times are UTC.
set -eu
DEST=/backups
KEEP_DAYS=14
log() { echo "[opencloud-backup $(date -u +%FT%TZ)] $*"; }

# Refuse to write to the VM's own disk if the NFS share isn't mounted.
grep -q " $DEST nfs" /proc/mounts || { log "ERROR: $DEST is not the NFS share, aborting"; exit 1; }
[ -s /source/config/opencloud.yaml ] || { log "ERROR: /source/config/opencloud.yaml missing, aborting"; exit 1; }

trap 'docker start opencloud >/dev/null && log "opencloud started"' EXIT
log "stopping opencloud"
docker stop -t 60 opencloud >/dev/null

snap=$(ssh -i /ssh/id_ed25519 -o UserKnownHostsFile=/ssh/known_hosts \
  -o BatchMode=yes -o ConnectTimeout=15 root@192.168.0.107 snapshot)
log "snapshot $snap"
DATE=${snap#*@}
case $DATE in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
  *) log "ERROR: unexpected snapshot name '$snap'"; exit 1 ;;
esac

tmp="$DEST/opencloud-$DATE.tar.gz.partial"
tar -czf "$tmp" -C /source .
mv "$tmp" "$DEST/opencloud-$DATE.tar.gz"
log "state saved: opencloud-$DATE.tar.gz ($(wc -c < "$DEST/opencloud-$DATE.tar.gz") bytes)"

find "$DEST" -maxdepth 1 -name 'opencloud-*.tar.gz' -mtime +$KEEP_DAYS -delete
log "done"
