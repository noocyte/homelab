# Nightly backup of Pocket ID to the ZFS share: /backups/<date>/ holds a
# consistent copy of both databases (SQLite online backup API, safe while
# Pocket ID runs): pocket-id.db (users, clients, keys) and francis.db (v3:
# admin settings, sessions, login codes), plus uploads/. 14 days are kept; the backup stack mirrors
# the folder to Jotta at 03:00.
#
# Run by Ofelia in the pocket-id-backup container.
# /data = /srv/pocket-id/data, /backups = /mnt/backups/pocket-id (NFS → ZFS).
#
# Restore: stop pocket-id, delete pocket-id.db-wal / -shm in
# /srv/pocket-id/data and francis.db-wal / -shm, copy pocket-id.db.backup
# and francis.db.backup there as pocket-id.db and francis.db and uploads/
# next to them, chown -R 1000:1000, start pocket-id. Komodo must
# still have the same POCKET_ID_ENCRYPTION_KEY.
import datetime
import os
import shutil
import sqlite3
import sys

DATA = "/data"
DEST = "/backups"
KEEP_DAYS = 14

# Refuse to write to the VM's own disk if the NFS share isn't mounted.
fstype = next((l.split()[2] for l in open("/proc/mounts") if l.split()[1] == DEST), None)
if not (fstype or "").startswith("nfs"):
    sys.exit(f"{DEST} is {fstype!r}, not NFS: ZFS share not mounted, aborting")

day = datetime.date.today().isoformat()
out = os.path.join(DEST, day)
tmp = out + ".partial"
shutil.rmtree(tmp, ignore_errors=True)
os.makedirs(tmp)

def backup(name):
    path = os.path.join(tmp, name + ".backup")
    src = sqlite3.connect(os.path.join(DATA, name))
    dst = sqlite3.connect(path)
    src.backup(dst)
    src.close()
    result = dst.execute("PRAGMA integrity_check").fetchone()[0]
    if result != "ok":
        shutil.rmtree(tmp)
        sys.exit(f"{name}: integrity check failed: {result}")
    return dst

dst = backup("pocket-id.db")
users = dst.execute("SELECT count(*) FROM users").fetchone()[0]
dst.close()
if not os.path.exists(os.path.join(DATA, "francis.db")):
    shutil.rmtree(tmp)
    sys.exit("francis.db missing: Pocket ID v3 keeps settings and sessions there")
backup("francis.db").close()

if os.path.isdir(os.path.join(DATA, "uploads")):
    shutil.copytree(os.path.join(DATA, "uploads"), os.path.join(tmp, "uploads"))

# Swap in atomically, so the offsite copy never sees a half-written folder.
shutil.rmtree(out, ignore_errors=True)
os.rename(tmp, out)

cutoff = (datetime.date.today() - datetime.timedelta(days=KEEP_DAYS)).isoformat()
for d in os.listdir(DEST):
    if len(d) == 10 and d[4] == "-" and d < cutoff:
        shutil.rmtree(os.path.join(DEST, d))

print(f"backup ok: {out} ({users} users, db {os.path.getsize(os.path.join(out, 'pocket-id.db.backup'))} bytes)")
