# Proxmox host (192.168.0.107, node `pve`)

Managed by hand. PVE 9.3.1, kernel 7.0.14-28-pve (updated 2026-12-05; the
2026-11-09 update notes and checklists are in issue #44). This file records what was set up, so it can be
done again on a fresh install. The nightly config tarball
(below) holds the exact files.

## Login

`root@pam` with password + TOTP, behind Cloudflare Access (Pocket ID) on
`proxmox.torvmyrvegen20.net`. **No Pocket ID (OIDC) realm, on purpose**
(decided 2026-12-21, #135):

- Pocket ID runs on docker-host, a VM on this host: when pve or docker-host
  is in trouble, which is when Proxmox is needed most, Pocket ID is down too.
- Access + an OIDC realm would make both locks the same Pocket ID session;
  now a stolen session or a Pocket ID hole still stops at password + TOTP.
- One admin, and Access already asks for the passkey: little to gain.

## Layout

| What | Details |
|---|---|
| ZFS pool `storage` | 4 disks, raidz1, mounted at `/storage`. Datasets `storage/immich` (zstd, atime off; sanoid snapshots), `storage/shares` (+ `media`, `archive`; sanoid snapshots), `storage/cloud` (OpenCloud, see below) |
| `ssd-pool` | LVM-thin on the SSD: system disks of VM 102, VM 200, LXC 100 |
| Network | `vmbr0` on `nic0`, 192.168.0.107/24, gw .1 |
| NFS export | `/storage/shares/backups` → .240 (VM 200), .63 (Home Assistant), .97 (desktop, fixed in UniFi), `rw,all_squash,anonuid=100000`. VM 200 mounts it as `/mnt/backups`; Home Assistant mounts its subfolder `homeassistant/` (HA → Settings → System → Storage, `NASBACKUP`); desktop `/var/mnt/bigbackup` |
| NFS export | `/storage/shares/archive` → .240 read-only (VM 200 `/mnt/archive`, for the Jotta backup), .97 read-write (desktop `/var/mnt/bigarchive`), same squash options |
| NFS export | `/storage/shares/media` → .97 only (desktop `/var/mnt/bigmedia`), `rw,all_squash,anonuid=1000,anongid=1000` (files belong to uid 1000). In `/etc/exports`, not the ZFS `sharenfs` property (off since 2026-12-18). VM 102 reads media through virtiofs, not NFS |
| NFS access | Only the addresses above (since 2026-12-18; before that the whole LAN could mount and write `backups`/`archive`/`media`). A new NFS client needs a fixed IP in UniFi and its own entry, then `exportfs -ra`. Tailnet devices that reach pve through the docker-host subnet router arrive as .240 |
| NFS export | `/storage/cloud` → 192.168.0.240 only, `all_squash,anonuid=1000,anongid=1000,crossmnt`. VM 200: `/mnt/cloud` (OpenCloud) |
| virtiofs mappings | `immich-fs` → `/storage/immich` (VM 102, VM 200 read-only), `media-fs` → `/storage/shares/media` (VM 102) |
| GPU passthrough | IOMMU on by kernel default (cmdline is just `quiet`); vfio modules in `/etc/modules`. GTX 1060 bound to `vfio-pci` at boot (see below). VM 102 `hostpci0: 01:00` |
| Shutdown order | `pve-guests` starts after `nfs-server` (see below), so the guests stop before the NFS server does |
| ZFS module options | `/etc/modprobe.d/zfs.conf`: `zfs_arc_max=3357540352` (ARC capped at ~3.1 GiB) and `zfs_expire_snapshot=0` (since 2026-12-19: snapshots mounted under `.zfs/snapshot` stay mounted until they are destroyed). The nightly Jotta sync reads `storage/cloud`'s snapshot over NFS; with the default 5-minute auto-unmount, the NFS server's cached handle and ZFS's unmount fought, and docker-host was left with "Stale file handle" (2026-12-18, the OpenCloud files were skipped). The file is also in the initramfs: after a change, `update-initramfs -u -k all`. Live value: `/sys/module/zfs/parameters/` |
| sanoid | `storage/immich`: 48 hourly, 14 daily, 8 weekly, 3 monthly |
| sanoid | `storage/shares` (recursive: backups, `archive`, `media`): 14 daily. NFS and Samba clients can't change or delete snapshots, so files deleted or encrypted through a share (desktop, docker-host, any LAN device) stay in the last 14 days of snapshots, even after the nightly Jotta mirror has copied the damage. Restore: copy from `/storage/shares/.zfs/snapshot/<name>/`, or `zfs rollback`. Snapshot names are in UTC |
| VM 102 `plex-enc` | Ubuntu 24.04, Immich (`compose/immich/`) + Plex |
| LXC 100 `nas-server` | Debian 13, Samba (.220): shares `Shares`, `Media`, `Backups` (user `jarle`), `Cabin` (user `cabin`, see the main README). Debian security updates install themselves (same files as the host, see below) |
| VM 200 `docker-host` | Flatcar, rebuilt from this repo (see main README) |

## OpenCloud storage (`storage/cloud`)

OpenCloud's files (`compose/opencloud` on VM 200). Own dataset, outside
`storage/shares` (LXC 100 / Samba must not see it), no child datasets.

```sh
zfs create -o xattr=sa -o atime=off -o compression=zstd storage/cloud
chown 1000:1000 /storage/cloud && chmod 750 /storage/cloud
echo '/storage/cloud  192.168.0.240(rw,sync,no_subtree_check,crossmnt,all_squash,anonuid=1000,anongid=1000)' >> /etc/exports
exportfs -ra
```

**Nightly snapshot** `storage/cloud@<YYYY-MM-DD>` (14 kept), triggered by
docker-host's OpenCloud backup job with its own SSH key, which can only run
`cloud-snapshot`:

```sh
install -m 755 proxmox/cloud-snapshot.sh /usr/local/sbin/cloud-snapshot
# /root/.ssh/authorized_keys links to /etc/pve/priv/authorized_keys
echo 'restrict,from="192.168.0.240",command="/usr/local/sbin/cloud-snapshot" ssh-ed25519 AAAA... opencloud-backup@docker-host' >> /etc/pve/priv/authorized_keys
```

## GPU passthrough and shutdown order

No NVIDIA driver on the host. The `.run`-installed 595 driver was removed on
2026-11-09: it can't drive Pascal cards anyway, and its DKMS build was a risk
on every kernel update. VM 102 has its own driver (580 branch).

```sh
cat > /etc/modprobe.d/vfio.conf <<'MODPROBE'
options vfio-pci ids=10de:1c02,10de:10f1
softdep nouveau pre: vfio-pci
softdep nova_core pre: vfio-pci
softdep nvidia pre: vfio-pci
softdep snd_hda_intel pre: vfio-pci
MODPROBE
cat > /etc/modprobe.d/blacklist-gpu-host.conf <<'MODPROBE'
blacklist nouveau
options nouveau modeset=0
blacklist nova_core
blacklist nvidia
blacklist nvidia_drm
blacklist nvidia_modeset
blacklist nvidia_uvm
blacklist nvidia_peermem
MODPROBE
update-initramfs -u -k all
# after boot: lspci -nnk -s 01:00  ->  "Kernel driver in use: vfio-pci" (both functions)
```

VM 200 mounts NFS exports from this host. Without the ordering below,
`nfs-server` stopped first on reboot, VM 200 hung unmounting its NFS mounts
and was hard-stopped after 180 s (seen 2026-11-09):

```sh
mkdir -p /etc/systemd/system/pve-guests.service.d
printf '[Unit]\nAfter=nfs-server.service\n' \
  > /etc/systemd/system/pve-guests.service.d/after-nfs-server.conf
systemctl daemon-reload
```

## Backups of the host and its guests

Set up 2026-11-03:

```sh
# Backup storage: a folder on the ZFS share (vzdump puts images in dump/)
mkdir -p /storage/shares/backups/proxmox/host
chown 100000:100000 /storage/shares/backups/proxmox /storage/shares/backups/proxmox/host
pvesm add dir backups-proxmox --path /storage/shares/backups/proxmox \
  --content backup --prune-backups keep-last=2 --is_mountpoint /storage/shares --shared 0

# Weekly images of LXC 100 + VM 102 (Datacenter → Backup)
pvesh create /cluster/backup --schedule "sun 01:00" --vmid 100,102 \
  --storage backups-proxmox --mode snapshot --compress zstd \
  --prune-backups keep-last=2 --enabled 1

# Nightly host config tarball
cp pve-config-backup.sh /usr/local/sbin/ && chmod 755 /usr/local/sbin/pve-config-backup.sh
cat > /etc/cron.d/pve-config-backup <<'EOF'
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
30 1 * * * root /usr/local/sbin/pve-config-backup.sh >/var/log/pve-config-backup.log 2>&1
EOF
```

The docker-host `backup` stack copies `/storage/shares/backups/proxmox` to
Jottacloud (`jottacrypt:proxmox`) every night at 03:00.

## Metrics: node-exporter (temperatures, ZFS, SMART)

Installed 2026-11-09, after the host update (on the un-updated host apt
wanted 14 core upgrades for it). VictoriaMetrics scrapes `:9100` as job
`proxmox-node`. Dashboards in Grafana → Proxmox: "Proxmox hardware:
temperatures and SMART" and "Node Exporter Full (pve)".

```sh
apt-get install --no-install-recommends \
  prometheus-node-exporter prometheus-node-exporter-collectors
# uses the smartmontools that PVE already has; skips ipmitool/nvme-cli/snmp
curl -s localhost:9100/metrics | grep -E '^(node_hwmon_temp_celsius|smartmon_device_smart_healthy)'
```

- `prometheus-node-exporter-smartmon.timer` (every 15 min) writes
  `/var/lib/prometheus/node-exporter/smartmon.prom`;
  `prometheus-node-exporter-apt.timer` writes pending updates and
  `node_reboot_required`.
- The HGST SAS disks report temperature, health and *grown defects* (their
  version of reallocated sectors) but no power-on hours. The SATA SSDs report
  the usual ATA attributes, including wear leveling.
- CPU temperatures come from `coretemp`. There is no hwmon sensor for the
  disks (SAS disks don't work with `drivetemp`), so disk temperatures come
  from SMART only. The GPU is passed through, so the host can't see its temperature.

## Alerts → phone (via Home Assistant)

Mail from the host can't leave it (no relayhost, and outbound port 25 to
`jarle@famnygaard.com`'s MX times out), so since 2026-11-13 Proxmox notifications also go to Home
Assistant as a webhook, and HA pushes them to the phone.

- HA automation **"Proxmox notifications"** (`automation.proxmox_notifications`):
  webhook trigger (POST, local only) → `notify.mobile_app_pixel_8_pro`, title
  `Proxmox: <title>`, message cut at 900 characters. The webhook ID is in
  `~/.config/homelab/pve-ha-webhook.txt` on the desktop.
- Proxmox target `ha-push` (Datacenter → Notifications), stored as a secret
  `hookid`:

```sh
B64(){ printf '%s' "$1" | base64 -w0; }
pvesh create /cluster/notifications/endpoints/webhook --name ha-push --method post \
  --url 'http://192.168.0.63:8123/api/webhook/{{ secrets.hookid }}' \
  --header "name=Content-Type,value=$(B64 application/json)" \
  --body "$(B64 '{"title": {{ json title }}, "message": {{ json message }}, "severity": {{ json severity }}}')" \
  --secret "name=hookid,value=$(B64 "$WEBHOOK_ID")"
# matcher: warnings/errors, plus all mail to root (ZFS ZED, smartd, cron),
# which proxmox-mail-forward turns into type=system-mail notifications
pvesh create /cluster/notifications/matchers --name phone --mode any \
  --match-severity warning --match-severity error \
  --match-field exact:type=system-mail --target ha-push
```

The built-in `default-matcher` (everything → `mail-to-root`) is disabled since
2026-12-05. While it was on, every weekly "backup successful" mail sat in the
postfix queue for 5 days, then the "Undelivered Mail Returned to Sender"
bounce went to root and on to the phone as a system-mail. Info notifications
(e.g. a successful vzdump) now go nowhere:

```sh
pvesh set /cluster/notifications/matchers/default-matcher --disable 1
```

Test:
`pvesh create /cluster/notifications/targets/ha-push/test`, or the real path:
`echo test | mail -s test root`.

## Logs → VictoriaLogs

Vector on the host forwards the systemd journal to Vector on docker-host
(`compose/victorialogs`), which puts it into the common log schema (`host`,
`service`, `level`, …). Config: `vector.yaml` in this folder. PVE 9 has no
rsyslog. Vector remembers its journal position and disk-buffers up to
256 MiB while docker-host is down.

```sh
curl -fLO https://packages.timber.io/vector/0.60.0/vector_0.60.0-1_amd64.deb
apt-get install -y ./vector_0.60.0-1_amd64.deb     # no repo added; pinned
cp vector.yaml /etc/vector/vector.yaml
systemctl enable --now vector
```

Query: `host:pve`, e.g. `host:pve service:pvedaemon.service`, `host:pve level:error`.

History: 2026-11-04 the journal went straight to VictoriaLogs with
`systemd-journal-upload` (package `systemd-journal-remote`); replaced by
Vector on 2026-11-05 so all sources share one schema.

## Freeze recovery: hardware watchdog + panic on lockup

Added 2026-11-13, after the host froze at ~06:30 with nothing in the journal
and stayed dead until it was reset by hand at 14:57. These settings don't fix a
freeze; they make the host reboot by itself and try to leave a trace.

```sh
# Chipset watchdog (Lynx Point TCO). systemd (PID 1) feeds it; if the host
# hangs for 60 s the board resets it. watchdog-mux is unused (no PVE HA) -
# if HA is ever enabled, set WATCHDOG_MODULE=iTCO_wdt in
# /etc/default/pve-ha-manager and remove RuntimeWatchdogSec, since only one
# process can hold /dev/watchdog.
echo iTCO_wdt > /etc/modules-load.d/watchdog.conf
mkdir -p /etc/systemd/system.conf.d
cat > /etc/systemd/system.conf.d/watchdog.conf <<'EOF'
[Manager]
RuntimeWatchdogSec=60s
RebootWatchdogSec=10min
EOF

# Soft/hard lockups and oopses become a panic; reboot 10 s after a panic.
cat > /etc/sysctl.d/90-lockup-panic.conf <<'EOF'
kernel.softlockup_panic = 1
kernel.hardlockup_panic = 1
kernel.panic_on_oops = 1
kernel.panic = 10
EOF
modprobe iTCO_wdt && sysctl --system && systemctl daemon-reexec
```

Check: `dmesg | grep -i watchdog` shows "Using hardware watchdog 'iTCO_wdt'",
`cat /sys/class/watchdog/watchdog0/state` is `active`.

After an unexpected reboot: the panic message (if the kernel got that far) is
saved in EFI pstore (`efi_pstore` backend) and copied to
`/var/lib/systemd/pstore/` at boot; `last -x` shows "crash" for the previous
boot. A silent hardware hang only trips the watchdog and leaves no message.

## Unattended security updates (host)

Since 2026-12-05 the host installs **Debian security updates** by itself
(`unattended-upgrades`, origin `trixie-security` only). Everything from the
Proxmox repo (qemu, pve-manager, the kernel) and normal Debian updates stay
manual: `apt update && apt dist-upgrade` by hand, as Proxmox recommends.

- When: the stock `apt-daily-upgrade.timer`, ~06:00-07:00, after the night's
  backups and the VM 102 patch run.
- Never reboots. Security updates don't include the kernel (that comes from
  the Proxmox repo). A patched library is only used by a long-running daemon
  after that daemon restarts; packages restart their own services, the rest
  catches up at the next manual update or reboot.
- Report: mail to root only on error, which the `phone` matcher pushes to the
  phone (see Alerts above). Log: `/var/log/unattended-upgrades/`.

Install (from this folder):

```sh
apt-get install -y unattended-upgrades
install -m 644 apt/20auto-upgrades apt/52homelab-security-only /etc/apt/apt.conf.d/
unattended-upgrade --dry-run -d 2>&1 | grep -E "Allowed origins|Packages that will be upgraded|No packages"
systemctl list-timers 'apt-daily*'
```

The dry run must list only the `Debian-Security` origin.

**nas-server (LXC 100)** uses the same two files (since 2026-12-18; it had
never been patched until then). Samba restarts itself when the package is
updated. Normal Debian updates and libc/openssl restarts stay manual:
`apt full-upgrade` in the container, then `pct reboot 100` when
`/run/reboot-required` exists (Samba is gone for ~10 s; NFS is served by the
host and isn't affected). `pct snapshot` doesn't work on this container
(the `/storage/shares` bind mount); take a thin-LVM snapshot of its root
disk instead: `lvcreate -s -n snap_vm-100-disk-0_<name> ssd-pool/vm-100-disk-0`.

```sh
pct exec 100 -- apt-get install -y unattended-upgrades
pct push 100 apt/20auto-upgrades /etc/apt/apt.conf.d/20auto-upgrades --perms 644
pct push 100 apt/52homelab-security-only /etc/apt/apt.conf.d/52homelab-security-only --perms 644
pct exec 100 -- unattended-upgrade --dry-run -d
```

## VM 102 notes

- node-exporter: Ubuntu's `prometheus-node-exporter` package (installed
  2026-12-16 with `apt-get install prometheus-node-exporter` through the
  guest agent), `:9100`, scraped by VictoriaMetrics as job `plex-enc-node`.
  Updated by the monthly patch run. Its recommended extras came along: the
  textfile collectors for pending apt updates (`apt_upgrades_pending`),
  SMART and NVMe (little use on a virtual disk, harmless).
- `qemu-guest-agent` runs inside the VM (installed 2026-11-03), so backups
  freeze the filesystem for a consistent image, and `qm guest exec 102 -- ...`
  works from the host.
- The disk has `discard=on,ssd=1` (since 2026-11-03), and Ubuntu's weekly
  `fstrim.timer` hands deleted blocks back to the thin pool. Without it the
  disk filled up with deleted data (97% allocated, 25 GB used) and the
  vzdump image was 101 GB.
- Ubuntu's unattended upgrades update the NVIDIA libraries but the kernel
  module only changes on reboot. Until then the GPU is unusable
  (`nvidia-smi`: "Driver/library version mismatch"); this took Plex down
  from 2026-07-24 until the reboot on 2026-11-03. If Plex or Immich ML acts
  up: check `nvidia-smi`, reboot the VM.
- Fix (2026-11-03, on the VM only; the weekly image includes it):
  `/etc/apt/apt.conf.d/52homelab-auto-reboot` makes unattended-upgrades
  reboot at 04:00 UTC when a reboot is required. The NVIDIA packages don't
  flag that themselves, so the same file adds an apt hook that runs
  `/usr/local/sbin/nvidia-reboot-check`, which touches
  `/var/run/reboot-required` when `modinfo -F version nvidia` differs from
  the loaded module in `/proc/driver/nvidia/version`.
- Driver packages (2026-11-09): only the 580 branch (Pascal legacy) is
  installed. `nvidia-driver-550` had become a transitional package that pulled
  in 580, so 580 was marked "automatic": purging 550 would have made apt (and
  unattended-upgrades) treat the whole 580 driver as removable. Fixed with
  `apt-mark manual nvidia-driver-580` before `apt-get purge nvidia-driver-550
  nvidia-utils-550`. Before removing an old driver branch, run
  `apt-get -s purge ...` and check the "no longer required" list.
- GPU metrics (2026-11-09): `compose/gpu-exporter` runs as
  `/home/jarle/gpu-exporter/compose.yaml` on the VM (nvidia_gpu_exporter,
  `:9835`, VictoriaMetrics job `gpu`). Grafana → Proxmox: "Nvidia GPU (VM 102
  plex-enc)" and the GPU row in "Proxmox hardware". Its "GPU driver" panel
  turns red when `nvidia-smi` fails, so a driver mismatch like the one above is
  visible right away.
  **Not a Komodo stack** (Komodo doesn't manage this VM): merging a change,
  e.g. a Renovate image update, deploys nothing. Deploy by hand, on VM 102
  as `jarle`:
  ```sh
  cd ~/gpu-exporter
  curl -fsSLO https://raw.githubusercontent.com/noocyte/homelab/main/compose/gpu-exporter/compose.yaml
  docker compose up -d
  ```

## VM 102 and nas-server: logs → VictoriaLogs

Same as on the host: Vector 0.63.0 (the version docker-host runs), from the
.deb without adding a repo, so neither apt upgrades nor `vm-patch.sh`
touch it. Each forwards its journal to Vector on docker-host, plus its own
log files and containers already in the common schema (`source` set).

| Guest | Config | Sends |
|---|---|---|
| VM 102 plex-enc | `vector-plex-enc.yaml` | journal; Docker containers (Immich, gpu-exporter; Node.js stack traces joined into one line); `Plex Media Server.log` as `service:plex` (Plex's own log file, it does not log to the journal) |
| LXC 100 nas-server | `vector-nas-server.yaml` | journal; Samba's `/var/log/samba/log.` as `service:samba` (Samba logs to files, `logging = file`) |

Install on VM 102 (from the host, as root in the VM through the guest
agent). The `vector` user needs the `docker` group to read container logs,
which is root-equivalent on this VM:

```sh
qm guest exec 102 -- bash -c 'cd /tmp && curl -fLO https://github.com/vectordotdev/vector/releases/download/v0.63.0/vector_0.63.0-1_amd64.deb && apt-get install -y ./vector_0.63.0-1_amd64.deb && rm vector_0.63.0-1_amd64.deb && usermod -aG docker vector'
qm guest exec 102 --pass-stdin 1 -- tee /etc/vector/vector.yaml < vector-plex-enc.yaml >/dev/null
qm guest exec 102 -- systemctl enable --now vector
```

Install on nas-server (no curl in the container, so the .deb is fetched on
the host; the `vector` user is in `adm`, which can read `/var/log/samba`):

```sh
curl -fLO https://github.com/vectordotdev/vector/releases/download/v0.63.0/vector_0.63.0-1_amd64.deb
pct push 100 vector_0.63.0-1_amd64.deb /tmp/vector.deb
pct exec 100 -- bash -c 'apt-get install -y /tmp/vector.deb && rm /tmp/vector.deb'
pct push 100 vector-nas-server.yaml /etc/vector/vector.yaml
pct exec 100 -- systemctl enable --now vector
```

Check: `host:plex-enc` / `host:nas-server` in VictoriaLogs within a minute.
After a config change, copy the file again and `systemctl restart vector`.

## VM 102: monthly patching

Since 2026-11-16 the host patches VM 102 by itself at **03:00 on the second
Sunday of the month** (after the Sunday 01:00 image backup). Unattended
upgrades inside the VM still install security updates nightly; this run also
takes the rest (Ubuntu `-updates`, Docker, the NVIDIA container toolkit),
which otherwise pile up.

`vm-patch.sh patch` (from `vm-patch.timer`):

1. Disk snapshot `auto-patch-YYYYMMDD` (no RAM state; works with the GPU and
   virtiofs attached, the guest agent freezes the filesystem for it). It
   covers the VM disk only, not the virtiofs shares on the ZFS pool.
2. `dpkg --configure -a`, `apt-get update` and `apt-get full-upgrade` inside
   the VM (keeps existing config files; no `autoremove`, see the driver note
   above). The guest agent only starts them as a separate unit
   (`systemd-run --unit=vm-patch-apt`) and then polls until it is done: run as
   a child of the agent, an upgrade of `qemu-guest-agent` restarted the agent
   and killed apt halfway (2026-12-13, Plex was left uninstalled). Apt log in
   the VM: `/var/log/vm-patch-apt.log`.
3. Reboots the VM when something was upgraded or a reboot is required.
4. Waits until `nvidia-smi`, Plex (`:32400/identity`), Immich
   (`:2283/api/server/ping`) and the GPU exporter (`:9835`) answer.
5. Mails root, which the `phone` matcher pushes to the phone:
   "VM 102 patched OK" or "VM 102 patch FAILED" with the reason. A failed
   run never rolls back by itself.

`vm-patch.sh prune` (from `vm-patch-prune.timer`, daily 05:30) deletes
`auto-patch-*` snapshots older than 5 days. A snapshot from a failed run is
kept until you decide: roll back with `qm rollback 102 auto-patch-YYYYMMDD`,
or remove it with `qm delsnapshot 102 auto-patch-YYYYMMDD` and
`rm /var/lib/vm-patch/auto-patch-YYYYMMDD.failed`. Host log:
`/var/log/vm-patch.log`.

Install (from this folder):

```sh
install -m 755 vm-patch.sh /usr/local/sbin/vm-patch.sh
install -m 644 systemd/vm-patch*.service systemd/vm-patch*.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now vm-patch.timer vm-patch-prune.timer
systemctl list-timers 'vm-patch*'
```

Run by hand: `systemctl start vm-patch.service` (Plex and Immich are down for
2–3 minutes during the reboot).
