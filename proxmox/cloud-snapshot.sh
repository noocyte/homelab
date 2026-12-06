#!/bin/bash
# Nightly ZFS snapshot of OpenCloud's files (storage/cloud), taken while
# OpenCloud is stopped. Runs only as the forced command of docker-host's
# opencloud-backup SSH key (see README → "OpenCloud storage"), which ignores
# whatever command the client asks for.
#
# Makes storage/cloud@<YYYY-MM-DD> (once per day), destroys date-named
# snapshots older than 14 days, prints the snapshot name.
# Installed as /usr/local/sbin/cloud-snapshot.
set -euo pipefail
DS=storage/cloud
KEEP_DAYS=14
TODAY=$(date +%F)

if ! zfs list -H -t snapshot -o name "$DS@$TODAY" >/dev/null 2>&1; then
  zfs snapshot "$DS@$TODAY"
fi

CUTOFF=$(date -d "$KEEP_DAYS days ago" +%F)
zfs list -H -t snapshot -o name -d 1 "$DS" | while read -r snap; do
  name=${snap#*@}
  if [[ $name =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && $name < $CUTOFF ]]; then
    zfs destroy "$snap"
  fi
done

echo "$DS@$TODAY"
