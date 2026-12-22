# Homelab

GitOps for the home lab. **Git is the source of truth**: the VM's operating
system config, the deployment tool (Komodo) and every app stack live in this
repo. Secrets do not.

```
Proxmox (192.168.0.107, "pve")             ← managed by hand, NOT updated (NVIDIA)
 ├─ VM 102  plex-enc     Immich + Plex     ← not managed here (yet)
 ├─ LXC 100 nas-server   Samba (.220)      ← file shares for PCs
 │  (pve itself exports /storage/shares/backups over NFS: docker-host, HA, desktop)
 └─ VM 200  docker-host  Flatcar (.240)    ← THIS REPO
     ├─ komodo.service   Komodo Core + Periphery (started by the OS)
     └─ Komodo stacks    everything in compose/ (deployed by Komodo from git)

secondpi (Raspberry Pi 3 B+, .241)         ← backup Pi-hole, Komodo Periphery
arr-stack (laptop-class PC, Ubuntu, .242)  ← Sonarr, Radarr, Prowlarr, SABnzbd, Seerr; NOT in this repo
```

| Path | What |
|---|---|
| `flatcar/docker-host.bu` | The VM's whole OS config (user, SSH key, mounts, Docker, Komodo) |
| `scripts/build-ignition.sh` | Turns the above into `build/docker-host.ign` (incl. secrets) |
| `komodo/compose.yaml` | Komodo itself |
| `komodo/sync/*.toml` | Which stacks exist, and how they are configured (Komodo "Resource Sync") |
| `compose/<app>/compose.yaml` | One folder per app |
| `secrets/`, `build/` | **Git-ignored.** Generated locally, contain passwords |

---

## Rebuilding the docker VM from scratch

The whole Proxmox host gone? Start with
[docs/disaster-recovery.md](docs/disaster-recovery.md); it tells you when to
come here.

Run on your desktop, in this repo, unless the step says *Proxmox shell*.

### 1. Build the Ignition config

```sh
scripts/build-ignition.sh
```

The first run creates `secrets/komodo.env` with random passwords and prints
the Komodo admin login. **Save the admin password in the password manager.**
Later runs reuse the same secrets. The output, `build/docker-host.ign`, is the
VM's config incl. secrets.

### 2. Copy it to Proxmox

```sh
scp build/docker-host.ign root@192.168.0.107:/var/lib/vz/snippets/docker-host.ign
```

### 3. Create the VM (*Proxmox shell*)

```sh
VM_ID=200
cd /var/lib/vz/import
wget -O flatcar.img https://stable.release.flatcar-linux.net/amd64-usr/current/flatcar_production_proxmoxve_image.img

qm create $VM_ID --name docker-host --onboot 1 \
  --bios ovmf --efidisk0 ssd-pool:1 \
  --machine q35 --args "-machine sata=off" \
  --cores 4 --memory 12288 --agent 1 \
  --net0 virtio,bridge=vmbr0 \
  --ipconfig0 ip=192.168.0.240/24,gw=192.168.0.1 --nameserver 1.1.1.1 \
  --virtio0 ssd-pool:0,import-from=/var/lib/vz/import/flatcar.img --boot order=virtio0 \
  --scsihw virtio-scsi-pci --scsi0 ssd-pool:cloudinit \
  --virtiofs0 immich-fs \
  --cicustom user=local:snippets/docker-host.ign

qm disk resize $VM_ID virtio0 128G
qm start $VM_ID
rm /var/lib/vz/import/flatcar.img
```

Notes:
- Ignition runs **once, on first boot**. To change OS config later: edit the
  `.bu` file, rebuild, and recreate the VM (data on `/srv` is on the VM disk,
  so restore it from backup, see below), or apply the change by hand and keep
  the `.bu` file in sync.
- Messages about cloud-init failing during boot are expected and harmless
  (Flatcar reads the same file with Ignition).
- The VM uses `1.1.1.1` for its own DNS on purpose, so it doesn't depend on
  the Pi-hole it runs.

### 4. Check the VM

```sh
ssh core@192.168.0.240
systemctl status komodo mnt-backups.mount mnt-immich.mount
docker ps
```

Komodo UI: **http://192.168.0.240:9120**. Log in as `admin`.

### 5. Connect Komodo to this repo (one time)

1. **Settings → Variables**: add every secret from the [table below](#secrets),
   each with **Secret** ticked.
2. **Syncs → New Resource Sync**, named `homelab`: repo `noocyte/homelab`,
   branch `main`, resource path `komodo/sync`. Save, then **Refresh** and
   **Execute**.

The sync creates all stacks and deploys those with `deploy = true`. From then
on the sync manages itself (`komodo/sync/sync.toml`).

### 6. Restore data

Each app keeps its data in `/srv/<app>` on the VM. Restore **before**
deploying the app, or stop it first.

| App | Restore from |
|---|---|
| backup | `rclone.conf` → `/srv/rclone/rclone.conf` (mode 600). The crypt password is in the password manager; the Jottacloud token can be recreated with `rclone config`. |
| trip-planner | a dated folder from `/mnt/backups/trip-planner/` → `/srv/trip-planner/storage/`, see `backup-db.py` |
| pocket-id | a dated folder from `/mnt/backups/pocket-id/` → `/srv/pocket-id/data/`, see `compose/pocket-id/backup-db.py`; needs the original `POCKET_ID_ENCRYPTION_KEY` |
| crafty | newest `/mnt/backups/crafty/nightly/crafty-<date>.tar.gz` → `/srv/crafty`, see `compose/crafty/backup.py` |
| teslamate | Postgres dump (`pg_dump`) → restore into the `database` service, see "Migrating TeslaMate" |

---

## Day to day

- **Change an app**: edit `compose/<app>/compose.yaml` (or its script), merge
  to `main`. Within 5 minutes the `homelab-gitops` procedure deploys the
  stacks whose files changed (`komodo/sync/procedures.toml`). It pauses
  02:00-03:59 so it can't interrupt the nightly dump and backup. To deploy
  right away: **Deploy** on the stack, or **Run** the procedure.
- **Add an app**: new folder in `compose/` and a `[[stack]]` entry in
  `komodo/sync/stacks.toml` with the `gitops` tag. Merge; the procedure
  syncs and deploys it.
- **Changed `komodo/sync/procedures.toml`?** The procedure can't update
  itself while it runs, so execute the `homelab` sync by hand once
  (Komodo → Syncs → homelab → Execute).
- **Is it working?** Komodo → Procedures → `homelab-gitops`: last run and its
  log. A failed run sends an alert.
- **Image updates**: Renovate opens a PR per update (`renovate.json5`), see
  [Image updates (Renovate)](#image-updates-renovate). Merge them one at a time.
- **OS updates**: automatic. Flatcar downloads updates and reboots in the
  04:30-05:30 window. A failed update rolls back by itself.
- **Logs / shell / container stats**: Komodo UI. In a terminal: `ssh core@192.168.0.240`,
  then `docker ...`, or `lazydocker`.

## Image updates (Renovate)

The Mend-hosted **Renovate** GitHub app (free) reads every `image:` in
`compose/*/compose.yaml` and `komodo/compose.yaml` and opens a PR when a newer
image exists. Rules are in `renovate.json5`:

- A release has to be **14 days old** before its PR appears. Exception:
  ghcr.io and registry.gitlab.com give Renovate no release dates, so those
  PRs come at once with the label **`check release age`**. Look at the
  release date (and release notes) before merging. Komodo is the exception
  to the exception: it is followed through its GitHub releases, which have
  dates, so its PRs wait the 14 days too.
- **OpenCloud** (`opencloudeu/opencloud-rolling`): PRs after 2 days, majors
  included, with a pre-merge checklist; see [Files (OpenCloud)](#files-opencloud).
- **Major versions** (Postgres 17 → 18, Mosquitto 1.6 → 2, ...) only appear
  after ticking them in the **Dependency Dashboard** issue.
- Moving tags (`postgres:17`, `rclone:1`, ...) are pinned to a digest, so a
  rebuilt tag becomes a PR too instead of changing on the next pull.
- At most 3 open PRs. **Merge one at a time** and let Komodo deploy it:
  several stacks deploying at once crash-looped `backup-scheduler` before.
- `komodo` PRs (label **`manual deploy`**): Komodo doesn't deploy itself;
  deploy on docker-host by hand.
- Not covered: Immich (`IMMICH_VERSION` pinned in `compose/immich/example.env`; other VM, see `compose/immich/README.md`), FerretDB/DocumentDB
  (versions tied to Komodo), the `docker:*-cli` image in `compose/opencloud`
  (must not be newer than docker-host's engine,
  see the rule in `renovate.json5`), our own `noocyte/*:latest` images, images
  pinned by digest only (osrm), Vector on pve/HA, the Grafana plugin version.

## Secrets

Stored as Komodo Variables (secret), used in `komodo/sync/stacks.toml` as
`[[NAME]]`. Keep a copy of each in the password manager.

| Variable | Used by |
|---|---|
| `PIHOLE_ADMIN_PASSWORD` | pihole |
| `CLOUDFLARE_API_TOKEN` | cloudflare-ddns (Zone DNS Edit + Account Filter Lists Edit) |
| `CLOUDFLARE_TUNNEL_TOKEN` | cloudflared |
| `ROUTER_GOOGLE_API_KEY`, `ROUTER_DATEX_USERNAME`, `ROUTER_DATEX_PASSWORD` | weatherrouter |
| `TESLAMATE_ENCRYPTION_KEY` | teslamate (**must** be the original key) |
| `TESLAMATE_DB_PASS` | teslamate |
| `TESLAMATE_TIBBER_TOKEN`, `TESLAMATE_ABRP_TOKEN` | teslamate |
| `TESLAMATE_SAIC_TOPIC_PREFIX`, `TESLAMATE_SAIC_DB_URI` | teslamate (saic2postgresql) |
| `MQTT_PASS_TESLAMATE`, `MQTT_PASS_ABRP`, `MQTT_PASS_SAIC2PG`, `MQTT_PASS_SAIC_GATEWAY`, `MQTT_PASS_HOMEASSISTANT` | teslamate (Mosquitto, one password per user; the last two are also set in Home Assistant) |
| `UNPOLLER_UNIFI_PASS` | unpoller (UniFi local account `unpoller`, View Only) |
| `PVE_EXPORTER_TOKEN` | pve-exporter (Proxmox API token `prometheus@pve!exporter`, PVEAuditor - read-only) |
| `HA_BACKUP_WEBHOOK` | backup (`backup-status.sh` → HA automation "Backup status"; `http://192.168.0.63:8123/api/webhook/<id>`) |
| `POCKET_ID_ENCRYPTION_KEY` | pocket-id (encrypts the signing keys in its DB; **must** be the original key) |
| `TRAEFIK_CF_DNS_API_TOKEN` | traefik (Cloudflare token `traefik-acme`: Zone DNS Edit on famnygaard.com only, for the Let's Encrypt DNS challenge) |
| `OPENCLOUD_IMPORT_RCLONE_PASS` | opencloud (`onedrive-import`: app token of jarle, rclone-obscured, expires 2027-06; temporary) |
| `HA_ALERT_WEBHOOK` | teslamate (Grafana alerting → HA automation "Homelab alerts"; `http://192.168.0.63:8123/api/webhook/<id>`, local only) |
| `GRAFANA_OIDC_CLIENT_SECRET` | teslamate (Grafana login with Pocket ID, client "Grafana") |
| `TRIP_OIDC_CLIENT_SECRET` | trip-planner (TRIP login with Pocket ID, client "TRIP") |

Not in Komodo: `secrets/komodo.env` (Komodo's own DB/admin/JWT secrets and its Pocket ID client secret,
embedded in the Ignition file) and `/srv/rclone/rclone.conf`.

## Backups

Every service writes its own backups to **one place**: the ZFS share
`/storage/shares/backups` on Proxmox (raidz1), mounted on the docker VM as
`/mnt/backups` (NFS), one folder per service. At 03:00 the `backup` stack
mirrors each folder, encrypted, to Jottacloud `jottacrypt:<folder>`. History
lives in the folders themselves (dated files). On Jotta, whatever a night's
mirror deletes or overwrites is moved to `jottacrypt:history/<date>/<folder>`
and kept 30 days (pruned at the end of `backup.sh`), so a night that copies
damaged backups (encrypted, wiped) doesn't destroy the good off-site copies.
`archive/` (Immich, OpenCloud files, personal archive) is kept forever and
never pruned. Restore after a bad night: copy `history/<date>/<folder>` back
over `<folder>` (the date is the night the damage arrived).
Immich is the exception: its library and DB dumps are synced straight from
`storage/immich`.

| Folder (`/mnt/backups/…`) | What | Written by, when | Kept |
|---|---|---|---|
| `komodo/` | Komodo DB (users, API keys, secret variables) | Komodo's "Backup Core Database" procedure, 01:00 | Komodo's setting |
| `teslamate/` | `teslamate` + `mg_ismart`, `pg_dump -Fc` | `compose/teslamate/dump.sh`, 02:30 (UTC in names) | 14 days |
| `trip-planner/<date>/` | DB copy + attachments, assets, config | `compose/trip-planner/backup-db.py`, 02:45 | 14 days |
| `pocket-id/<date>/` | Pocket ID DB copies (`pocket-id.db`, `francis.db`) + uploads (restore also needs the Komodo secret `POCKET_ID_ENCRYPTION_KEY`) | `compose/pocket-id/backup-db.py`, 02:55 | 14 days |
| `opencloud/` | OpenCloud config + state (`/srv/opencloud`, tar.gz), taken while OpenCloud is stopped, together with the ZFS snapshot of `storage/cloud` | `compose/opencloud/backup.sh`, 02:20 | 14 days |
| `victoriametrics/latest/` | Full DB, incremental | `vmbackup` sidecar, 02:50 | latest only |
| `homeassistant/` | HA backups (encrypted by HA, ~1.5 GB each) | HA, ~05:30, over NFS (HA network storage `NASBACKUP`) | HA keeps 10 |
| `proxmox/dump/` | VM 102 + LXC 100 whole images (vzdump, zstd) | Proxmox backup job, Sun 01:00 | 2 per guest |
| `onedrive/<name>/` | personal OneDrive, one-way copy; deleted/changed files kept 30 days in `onedrive/.deleted/<date>/` | `compose/backup/onedrive.sh`, 02:00 | mirror of OneDrive |
| `homeassistant-cabin/` | the cabin's Home Assistant backups (encrypted by HA, ~13 MB) | cabin HA, 01:00, over Tailscale → Samba share `Cabin` (see Remote access) | HA's setting |
| `crafty/nightly/` | Crafty DB + config + all Minecraft servers | `compose/crafty/backup.py`, 02:40 | 14 days |
| `crafty/server-backups/` | Crafty's own per-server backups | Crafty's UI | Crafty's setting |
| `arr-stack/<date>/` | Sonarr, Radarr, Prowlarr, SABnzbd and Seerr settings + databases (contains API keys and the Usenet login); no media | `arr-backup.timer` on arr-stack (`/opt/arr-stack/backup.py`), 02:35 | 14 days |
| `proxmox/host/` | Proxmox host config | `proxmox/pve-config-backup.sh`, 01:30 | 14 days |
| *(archive)* | `/storage/shares/archive`: personal archive from the old NAS (KNX project, code, old configs) | by hand | changed/deleted kept in `jottacrypt:archive/personal-archive/<date>` |
| *(OpenCloud files)* | `storage/cloud`: tonight's ZFS snapshot (02:20, OpenCloud stopped), read from `/mnt/cloud/.zfs/snapshot/<date>` | `backup.sh` → `jottacrypt:cloud`, 03:00 | changed/deleted kept forever in `jottacrypt:archive/cloud/<date>`; ZFS snapshots 14 days on pve |
| *(Immich)* | library + Immich's DB dumps | Immich; synced from `/mnt/immich` | changed/deleted kept in `jottacrypt:archive/immich/<date>` |

All the jobs refuse to write if the share isn't mounted (nothing lands on
the VM's own disk), and `backup.sh` skips the mirror then, so an empty mount
can't wipe Jotta.

### Backup status and alerts

`compose/backup/backup-status.sh` runs every 15 min (Ofelia, in
`rclone-backup`). It finds the newest backup of each job in the table above,
and reads when each folder last reached Jotta (`backup.sh` writes
`/srv/rclone/status/offsite-<folder>` after a good sync; `onedrive.sh` writes
`onedrive/.status-<name>`). A backup is **late** when its newest file is
older than its interval + 4 h (daily 28 h, vzdump 7 d 4 h); off-site when a
folder hasn't reached Jotta for 36 h.

- **Grafana → Backups**: status table per job, off-site table, sizes over time
  (numbers pushed to VictoriaMetrics as `backup_*`).
- **Home Assistant**: automation "Backup status" (webhook). Every run sets
  `input_text.backup_status` ("All 9 OK" / "1 of 9 late: crafty") and
  `input_datetime.backup_status_last_report`; a backup turning late, and
  recovering, sends a phone notification once. If no report arrives for 2 h,
  HA sends "Backup monitor silent".
- The webhook URL is the Komodo secret `HA_BACKUP_WEBHOOK`
  (`http://192.168.0.63:8123/api/webhook/<id>`, local only; the id is in the
  HA automation's webhook trigger).

### OneDrive copies

`rclone-onedrive` (in the `backup` stack) copies every account in
`/srv/rclone-onedrive/rclone.conf` named `onedrive-<name>` to
`/mnt/backups/onedrive/<name>` at 02:00. Read-only towards OneDrive.
Accounts today: `onedrive-jarle` (~630 GB). Personal Vault is not copied
(locked; rclone can't read it).

After a good copy, `onedrive.sh` measures it (exact `du`, ~3.5 min over
NFS) and asks OneDrive how much it holds (`rclone about`, 3 s), and writes
both to `onedrive/.size-<name>`. Grafana shows them as "Newest size" (the
copy), "Folder total" (copy + `.deleted/`) and "In source". OneDrive's
number is a few % higher (Personal Vault, version history); if the gap
grows, the copy is falling behind.

Add an account (the owner logs in once):

1. On a desktop with a browser:
   `podman run --rm -it --network host docker.io/rclone/rclone:1 authorize onedrive`
   → log in to Microsoft in the browser → copy the token it prints
   (the `{"access_token":…}` line).
2. On the docker VM:
   `docker exec rclone-onedrive rclone config create onedrive-<name> onedrive token '<token>' drive_type personal drive_id <id> --non-interactive`.
   The drive id: `GET https://graph.microsoft.com/v1.0/me/drive` with the
   token's `access_token` as Bearer → `id`. Check with
   `docker exec rclone-onedrive rclone about onedrive-<name>:`.

The first copy of an account downloads everything and can take more than a
night; later runs copy only changes. If a login expires (unused for 90
days, or a password change), redo both steps.

**Keys needed to restore** (password manager): the rclone crypt password
*and* salt (`password`/`password2` in `rclone.conf`; without them nothing on
Jotta can be read) and Home Assistant's backup encryption key (HA →
Settings → System → Backups → emergency kit).

Not backed up: `/storage/shares/media`, `/storage/shares/public`,
`/storage/shares/rips` (DVD images), `/storage/shares/emu` (games). VM 200 (docker-host) is rebuilt from
this repo rather than imaged.

Bandwidth: both rclone containers are limited to 100 Mbit/s between 06:00
and 00:00 and run at full speed at night (`RCLONE_BWLIMIT` in
`compose/backup/compose.yaml`).

Scheduling is Ofelia (in the `backup` stack), driven by `ofelia.*` labels on
the containers.

Ofelia reads the labels only when it starts. Stacks with backup jobs
restart `backup-scheduler` after each deploy (`post_deploy` in
`komodo/sync/stacks.toml`). If you change `ofelia.*` labels some other way,
restart `backup-scheduler` yourself and check its log for
`New job registered`.

**Is a backup running?** `backup-scheduler` log: a `Started` line with no
`Finished` after it means yes. To be sure (also catches manual runs), run `ps`
in the `rclone-backup` terminal and look for `backup.sh` / `rclone sync`. Avoid
redeploying the backup stack between 02:30 and ~03:15.

**Restore TeslaMate** (tested 2026-11-02): start an empty `postgres:17`,
`createdb mg_ismart`, then `pg_restore -d teslamate <dump>` and
`pg_restore -d mg_ismart <dump>`.

## Ports on 192.168.0.240

| Port | App |
|---|---|
| 53 tcp/udp | Pi-hole DNS |
| 80 / 443 | Traefik: HTTPS for LAN/Tailscale-only apps (OpenCloud at cloud.famnygaard.com), Let's Encrypt via Cloudflare DNS; 80 only redirects |
| 8080 | Pi-hole admin (`/admin`) |
| 9120 | Komodo |
| 8300 | trip-planner |
| 1411 (127.0.0.1 only) | Pocket ID (public via identity.famnygaard.com, cloudflared) |
| 3010 | Immich Public Proxy (shared links, public via share.famnygaard.com) |
| 8200 | weatherrouter |
| 4000 / 3000 | TeslaMate / Grafana |
| 1883 | Mosquitto (MQTT), login required, see [MQTT users](#mqtt-users-mosquitto) |
| 5000 | OSRM |
| 8428 | VictoriaMetrics (HA writes here, Grafana reads; web UI at `/vmui`) |
| 9428 | VictoriaLogs (central logs; web UI at `/select/vmui`, kept 30 days, no backup) |
| 5514/udp | Syslog into Vector → VictoriaLogs (UniFi) |
| 6000 | Vector protocol: journals (and container/file logs) from Vector on pve, Home Assistant OS, VM 102 plex-enc, LXC 100 nas-server and secondpi |
| 9130 | unpoller (`/metrics`, scraped by VictoriaMetrics) |
| 9617 | pihole-exporter (`/metrics`, scraped by VictoriaMetrics) |
| 9221 | pve-exporter (`/pve?target=192.168.0.107`, scraped by VictoriaMetrics) |
| 9100 | node-exporter for docker-host itself (`/metrics`, scraped by VictoriaMetrics) |
| 8098 | cAdvisor, per-container CPU/memory (`/metrics`, scraped by VictoriaMetrics) |
| 9115 | blackbox_exporter, service probes (`/probe`, used by VictoriaMetrics), see [Service probes](#service-probes) |
| 41641/udp | Tailscale (host network) |
| *(none)* | MCP servers: only on the tailnet node `homelab-mcp`, see [MCP for AI agents](#mcp-for-ai-agents) |
| 8443, 8123, 19132/udp, 25500-25600 | Crafty / Minecraft (router port forwards point here) |

## Migrating TeslaMate (from serverlite)

The database is the valuable part. The data is copied, never moved: serverlite
stays untouched until the new instance is verified.

*Done 2026-11-02.* Kept for reference:

1. On serverlite: stop everything except the database
   (`docker compose stop teslamate teslamateagile abrp saic2postgresql grafana`).
2. Dump both databases: `pg_dump -Fc` of `teslamate` and `mg_ismart`.
3. Copy the dumps to the new VM and check their checksums.
4. On the new VM: start only `database`, restore both dumps, compare row counts
   with serverlite.
5. Copy `osrm-data` (or run `osrm-setup.sh`); the mosquitto config comes from git.
6. Set `deploy = true` for teslamate in `komodo/sync/stacks.toml`, push,
   execute the sync, and check the TeslaMate UI and Grafana.
7. Only then stop TeslaMate on serverlite.

## MQTT users (Mosquitto)

The broker in `compose/teslamate` refuses anonymous clients. Each client has
its own user; the passwords are the Komodo secrets `MQTT_PASS_*`.

| User | Client | Login set in |
|---|---|---|
| `teslamate` | TeslaMate | `compose/teslamate/compose.yaml` |
| `abrp` | teslamate-abrp | `compose/teslamate/compose.yaml` |
| `saic2pg` | saic2postgresql | `compose/teslamate/compose.yaml` |
| `saic-gateway` | SAIC MQTT Gateway (HA add-on) | HA: the add-on's configuration, `MQTT_USER` / `MQTT_PASSWORD` |
| `homeassistant` | HA MQTT integration | HA: MQTT → Reconfigure |

- `mosquitto/start.sh` builds the password file in memory when the container
  starts. New user: add it there, in `compose.yaml`, in
  `komodo/sync/stacks.toml` and as a Komodo secret.
- `mosquitto.conf` is reloaded on deploy without a restart. A change to only
  `start.sh` needs `docker restart teslamate-mosquitto-1` on docker-host.
- Retained messages are kept in memory only. After a broker restart, topics
  stay empty until the client publishes them again; restarting TeslaMate
  brings its values back.

## Home Assistant history (VictoriaMetrics)

HA keeps detailed history for 10 days. Numbers we want for years (energy,
temperatures) also go to VictoriaMetrics (`compose/victoriametrics`), which
keeps them forever. Grafana reads them through the `VictoriaMetrics` data
source.

HA side (on the HA box, not managed from this repo): HA's built-in InfluxDB
integration, v1 API - VictoriaMetrics accepts it. Since HA 2026.3 the
connection lives in the UI (Settings → Devices & services → InfluxDB:
API version 1, host `192.168.0.240`, port `8428`, database `homeassistant`,
no credentials). What to send stays in `configuration.yaml`; connection keys
there trigger a "deprecated YAML" repair (removed 2026-11-21):

```yaml
influxdb:
  # Metric names like sensor__temperature_value / sensor__energy_value,
  # with an entity_id label - easy to query in Grafana.
  measurement_attr: domain__device_class
  include:
    domains:
      - sensor
```

HA also sends every attribute as its own series; `relabel.yml` drops all but
the `*_value` series on arrival.

Restart HA, then check in VictoriaMetrics' UI (`http://192.168.0.240:8428/vmui`)
with the query `{entity_id=~".+"}`. Only numeric values are stored; text
states and text attributes are dropped.

Restore: `vmrestore` from `/mnt/backups/victoriametrics/latest` (or its copy
in `jottacrypt:victoriametrics`), see `compose/victoriametrics/compose.yaml`.

Dashboards from this data: Grafana folder **Energy**
(`compose/teslamate/grafana/dashboards/energy/`) - *Now* (live power, today,
capacity tariff), *Consumption vs weather* (daily kWh vs outdoor temperature,
heating curve) and *Price and cost* (per month, paid vs average price, hour
of day). They use the HA entity ids (Tibber `*_torvmyrvegen_20`, Nord Pool
NO2, Easee, `utetemperatur`); renaming those in HA breaks the panels. Costs
are Tibber's energy cost - grid tariff (nettleie) is not included.

## UniFi statistics (unpoller)

`compose/unpoller` reads the UniFi controller (UDR Ultra, 192.168.0.1) with
a read-only account and exposes the numbers on `:9130/metrics`.
VictoriaMetrics scrapes them every 30 s (`compose/victoriametrics/scrape.yml`)
and keeps them with the rest. Dashboards: Grafana folder **UniFi**, from
UnPoller's official set (grafana.com 11311-11315), in
`compose/teslamate/grafana/dashboards/unifi/`.

UniFi account: UniFi → Admins & Users → Create New Admin → "Restrict to
local access only", username `unpoller`, role **View Only** for Network.
Its password is the Komodo secret `UNPOLLER_UNIFI_PASS`.

## Host and container metrics

`compose/host-metrics` runs node-exporter (`:9100`) and cAdvisor (`:8098`)
on docker-host; VictoriaMetrics scrapes both every 30 s (jobs
`docker-host-node` and `cadvisor`). The Proxmox per-VM memory figure counts
page cache as used, so for real headroom use these:

- VM headroom: `node_memory_MemAvailable_bytes{job="docker-host-node"}`
- OOM kills in the VM: `increase(node_vmstat_oom_kill{job="docker-host-node"}[1h])`
- Per container, real memory: `container_memory_rss{name!=""}`
  (`container_memory_usage_bytes` includes page cache, e.g. rclone-backup
  after the nightly run looks like ~3 GB but holds almost nothing itself)
- Per container, OOM: `container_oom_events_total`

cAdvisor is limited to the cpu, memory and oom_event collectors. VM 102
(plex-enc) has its own node-exporter (Ubuntu package, job `plex-enc-node`,
see `proxmox/README.md` → "VM 102 notes"), e.g.
`node_filesystem_avail_bytes{job="plex-enc-node",mountpoint="/"}`.
secondpi has one too (job `secondpi-node`, see "Backup DNS (secondpi)").

Dashboard: **Grafana → Proxmox → docker-host memory**. "Node Exporter Full"
in the same folder also shows docker-host (pick job `docker-host-node`).

### Service probes

`compose/blackbox` runs blackbox_exporter on docker-host (host network,
`:9115`). VictoriaMetrics asks it every 30 s to probe each service and
stores `probe_success` (1 = answers) with a `service` label. Targets are in
`compose/victoriametrics/scrape.yml` (jobs `blackbox-*`), modules in
`compose/blackbox/blackbox.yml`.

| service | Probe |
|---|---|
| plex | `http://192.168.0.52:32400/identity` |
| immich | `http://192.168.0.52:2283/api/server/ping` |
| home-assistant | `http://192.168.0.63:8123/manifest.json` |
| grafana / teslamate / komodo / immich-public-proxy | `127.0.0.1` on :3000 `/api/health`, :4000, :9120, :3010 |
| pocket-id | `https://identity.famnygaard.com/healthz`, through Cloudflare and cloudflared, so a tunnel outage counts too |
| opencloud | `https://192.168.0.240/status.php` with Host/SNI `cloud.famnygaard.com` (the name has no public DNS record) |
| samba / nfs | TCP connect to 192.168.0.220:445 (LXC 100) and 192.168.0.107:2049 (pve) |
| pihole / pihole-secondpi | DNS query for the local record `docker-host.home.lan` on .240 / .241 |

Probe by hand: `curl 'http://192.168.0.240:9115/probe?module=http_2xx&target=http://192.168.0.52:32400/identity'`.
Down right now: `probe_success == 0` in VictoriaMetrics (`/vmui`), also
through the MCP server.

The probes run on docker-host, so they cannot report docker-host or pve
itself being down.

### Alerts (Grafana → Home Assistant → phone)

Grafana alerting (off in the TeslaMate image, switched on in
`compose/teslamate/compose.yaml`) evaluates the rules in
`compose/teslamate/grafana/provisioning/alerting-homelab.yml` and posts to
the Komodo secret `HA_ALERT_WEBHOOK`; HA automation **"Homelab alerts"**
(`automation.homelab_alerts`, webhook, local only) pushes title + message to
the phone, high priority while firing. A resolved message follows when the
condition clears; a still-firing alert repeats after 24 h.

| Alert | Condition |
|---|---|
| docker-host memory low | MemAvailable < 15 % for 10 min |
| OOM kill | kernel OOM kill on docker-host or pve (last 10 min) |
| Container OOM | a container hit its memory limit / was OOM-killed (names it) |
| Proxmox updates pending | pve has had updates waiting all of the last 14 days |
| Pocket ID passkey added | a passkey was registered on any account (last 5 min, names the IP) |
| Pocket ID login code used | a one-time login code was exchanged for a session (last 5 min, names the IP) |
| Service down | a [service probe](#service-probes) has failed for 5 min (one alert per service, names it) |
| Service probes missing | the `blackbox-*` scrapes fail or return nothing for 10 min (blackbox stack down) |
| secondpi under-voltage | the Pi's under-voltage alarm (`node_hwmon_in_lcrit_alarm_volts`, job `secondpi-node`) seen in every 10-min window for 10 min (charger failing) |

Change rules in the file and merge (Grafana restarts and reloads them);
provisioned rules can't be edited in the Grafana UI. A Proxmox kernel update
does not set "reboot required", so there is no alert for that: check
`uname -r` against the newest `/boot/vmlinuz-*` after an update.

## Central logs (VictoriaLogs)

`compose/victorialogs`: VictoriaLogs keeps 30 days (max 15 GiB, no backup).
Query in vmui (http://192.168.0.240:9428/select/vmui) or Grafana → Explore →
**VictoriaLogs**. Pick a long enough time range: quiet services (Pi-hole) only
log on start/reload.

Everything goes through Vector (`compose/victorialogs/vector.yaml`), which
gives all sources one schema:

| Field | Values |
|---|---|
| `host` (stream) | `docker-host`, `pve`, `homeassistant`, `plex-enc`, `nas-server`, `secondpi`, `UCGULT` |
| `service` (stream) | compose project, container or systemd unit, syslog app (`unifi` for UniFi events) |
| `container` (stream) | container name (docker-host, plex-enc, secondpi; HA OS core/Supervisor/add-ons) |
| `level` | `debug` `info` `notice` `warning` `error` `critical` `unknown` |
| `source` | `docker`, `journald`, `syslog`, `file` |

`level` comes from journald priority / syslog severity (not for containers:
Docker's journald driver only knows stdout/stderr), otherwise from the
text (JSON `level`, `level=`, `INFO`/`[ERROR]`/`▶ NOTICE`, `info:`, `[info]`,
Postgres `LOG:`). HA Core's multi-line entries (tracebacks) are merged back
into one log line. Blank lines are dropped.
Komodo's routine database chatter (ferretdb "Command handled … ok", postgres
"cron job …", ~19k lines/hour) is dropped.

| Source | How | Example query |
|---|---|---|
| Containers on docker-host | Vector, Docker API | `service:pihole`, `level:error` |
| docker-host itself | Vector, `/var/log/journal`: kernel messages and level warning or worse | `host:docker-host source:journald`, `service:kernel` |
| Proxmox host | Vector on pve, journal → 6000/tcp (see `proxmox/README.md`) | `host:pve service:pvedaemon.service` |
| VM 102 plex-enc | Vector on the VM: journal, containers, Plex's server log → 6000/tcp (see `proxmox/README.md`) | `host:plex-enc service:plex`, `service:immich level:error` |
| LXC 100 nas-server | Vector in the container: journal, Samba log → 6000/tcp (see `proxmox/README.md`) | `host:nas-server service:samba` |
| secondpi | Vector on the Pi: journal, containers → 6000/tcp (see "Backup DNS (secondpi)") | `host:secondpi`, `host:secondpi Undervoltage` |
| Home Assistant OS | Vector add-on, journal → 6000/tcp (see below) | `service:homeassistant level:error`, `service:hassio_supervisor` |
| UniFi (UCG Ultra) | syslog (CEF) → 5514/udp | `service:unifi`, `event:"Wired Client Disconnected"` |

UniFi setting (Network 10.6): Settings → **CyberSecure → Traffic Logging** →
Activity Logging (Syslog) = **SIEM Server**, `192.168.0.240` port `5514`.
Contents: all except "Firewall Default Policy" (very noisy). Debug Logs and
Netconsole off. Set 2026-11-05.

UniFi sends CEF. Vector (`compose/victorialogs/vector.yaml`) unpacks it: the
readable text becomes the message, the event name goes to `event`, and all
details to `unifi.*` (e.g. `unifi.UNIFIclientAlias:"Google Streamer 4K"`).
The time comes from UniFi's own UTC field.

Home Assistant OS has no package manager, so Vector runs as twiebe's
community add-on (<https://github.com/twiebe/hassos-addons>, Vector 0.60.0).
It reads the whole HA OS journal (Core, Supervisor, every add-on, the host)
and runs our own `homeassistant/vector.yaml` (option **Override Config** on;
the file goes in `/addon_configs/<repo>_vector/vector.yaml`, e.g. with the
SSH add-on). Like pve it only forwards; the schema is applied on docker-host.
Auto-update is off for the add-on: it is a one-person project with a
prebuilt image, so update it deliberately.

## Login (Pocket ID)

`compose/pocket-id`: passkey login (OpenID Connect) for the family at
**https://identity.famnygaard.com**. Public through the Cloudflare tunnel;
port 1411 listens on 127.0.0.1 only (for cloudflared).

- `APP_URL` must never change: passkeys are bound to `identity.famnygaard.com`.
- Every user is in the group `familie`; every app client allows only `familie`.
- Group `admin` (only jarle) gives the admin role in apps that map groups to roles (Grafana).
- Email login codes are off. The admin makes one-time login codes (1 hour).
- Restore needs the backup **and** the Komodo secret `POCKET_ID_ENCRYPTION_KEY`.
- Alerts to the phone: a passkey added, a one-time login code used.
- Security releases go in without the two-week wait.

**Apps that log in with Pocket ID:**

| App | Pocket ID client | Configured in |
|---|---|---|
| Cloudflare Access | "Cloudflare Access": confidential, PKCE | `cloudflare/` (OpenTofu); ID + secret in GitHub secrets |
| Immich | "Immich": confidential, PKCE; callbacks `https://photos.famnygaard.com/auth/login`, `https://photos.famnygaard.com/user-settings`, `app.immich:///oauth-callback` | Immich → Administration → Settings → Authentication → OAuth (by hand) |
| OpenCloud | "OpenCloud Web" + `OpenCloudDesktop`, `OpenCloudAndroid`, `OpenCloudIOS`: all public, PKCE | `compose/opencloud`, see [Files (OpenCloud)](#files-opencloud) |
| Grafana | "Grafana": confidential, PKCE; callback `https://grafana.torvmyrvegen20.net/login/generic_oauth`; group `admin` → Admin, everyone else Viewer | `compose/teslamate` (`GF_AUTH_GENERIC_OAUTH_*`); local `admin` login stays as the fallback |
| TRIP | "TRIP": confidential, **no PKCE** (TRIP 1.50 doesn't send it); callback `https://trip.famnygaard.com/auth`; users matched by Pocket ID username, created on first login | `compose/trip-planner` (`OIDC_*`); password login is off while OIDC is set, so no fallback when Pocket ID is down |
| Komodo | "Komodo": confidential, PKCE, **group `admin` only**; callback `https://komodo.torvmyrvegen20.net/auth/oidc/callback` | `komodo/compose.env.example` → `/etc/komodo/compose.env` on docker-host (secret only there and in `secrets/komodo.env`); registration off, Pocket ID is linked to the existing user under Settings → Profile; password login stays |

Client secrets: password manager.

**Add a new app:**

1. Does it support OpenID Connect? Yes: create a client in Pocket ID
   (allowed group `familie`), configure the app, add it to the table above.
2. No: put it behind Cloudflare Access (`cloudflare/apps.auto.tfvars`,
   `access = "family"`).

**Add a family member:**

1. Pocket ID → Users → Add: username, name, email (same as in Immich),
   group `familie`.
2. ⋯ → Login Code (1 hour), send the link to them directly.
3. They open it on their phone and create a passkey (iOS 16+ / Android 9+,
   screen lock on).
4. They log in to Immich and OpenCloud once; the accounts are created or
   linked by email.

**Remove access**: disable the user in Pocket ID, and in Immich and
OpenCloud to end open sessions.

**Immich phone app**: server URL `http://192.168.0.52:2283` (home and
Tailscale); Cloudflare Access blocks the app on `photos.famnygaard.com`.
Password login back on if OAuth breaks: `immich-admin enable-password-login`
on plex-enc.

## Files (OpenCloud)

`compose/opencloud`: **https://cloud.famnygaard.com**, LAN and Tailscale
only.

| Piece | Where |
|---|---|
| Files | ZFS `storage/cloud` on pve → NFS `/mnt/cloud` on docker-host → `/mnt/cloud/users` in the container (plain folder tree). Nothing else writes there. |
| State | `/srv/opencloud/config` (generated secrets) and `/srv/opencloud/data` |
| HTTPS | Traefik (`compose/traefik`), Let's Encrypt |
| Name | Pi-hole record `cloud.famnygaard.com → 192.168.0.240` (both Pi-holes); Tailscale split DNS `famnygaard.com → 192.168.0.240`. Phones with private DNS need Tailscale on, also at home. |
| Login | Pocket ID; accounts are created on first login |
| Roles | Claim `opencloud_role`: group `familie` = `opencloudUser`; admins get a user-level claim `opencloudAdmin` |

**Pocket ID clients** (all public, PKCE, group `familie`): "OpenCloud Web"
(ID in `komodo/sync/stacks.toml`; callbacks `/`, `/oidc-callback.html`,
`/oidc-silent-redirect.html`; logout callback the site), `OpenCloudDesktop`
(`http://127.0.0.1`, `http://localhost`), `OpenCloudAndroid`
(`oc://android.opencloud.eu`), `OpenCloudIOS` (`oc://ios.opencloud.eu`).

**Updates**: Rolling channel (`opencloudeu/opencloud-rolling`). Renovate
opens the PR 2 days after a release. Before merging: read the release notes,
snapshot `storage/cloud` (on pve: `zfs snapshot storage/cloud@pre-<version>`)
and copy `/srv/opencloud`. One release at a time; no downgrades (going back =
restore both). Both containers use the same tag.

**First setup on docker-host** (before the first deploy):

```sh
sudo install -d -o 1000 -g 1000 -m 750 /srv/opencloud /srv/opencloud/config /srv/opencloud/data /srv/opencloud/data/storage
sudo install -d -o 1000 -g 1000 -m 750 /mnt/cloud/users
sudo install -d -m 700 /srv/opencloud-backup/ssh
sudo ssh-keygen -t ed25519 -N '' -C opencloud-backup@docker-host -f /srv/opencloud-backup/ssh/id_ed25519
ssh-keyscan -t ed25519 192.168.0.107 | sudo tee /srv/opencloud-backup/ssh/known_hosts
```

Then add the public key on pve (`proxmox/README.md` → OpenCloud storage)
and check the host key fingerprint against pve's.

**Backup** (nightly):

| Step | How | Kept |
|---|---|---|
| 02:20 | `compose/opencloud/backup.sh` stops `opencloud` (~1 min), has pve snapshot `storage/cloud@<date>`, saves `/srv/opencloud` → `/mnt/backups/opencloud/opencloud-<date>.tar.gz`, starts it again | 14 days each |
| 03:00 | `compose/backup/backup.sh` syncs the snapshot to `jottacrypt:cloud`; changed/deleted files go to `jottacrypt:archive/cloud/<date>` | forever |

Only the 03:00 sync reads `/mnt/cloud/.zfs/snapshot`. Over NFS, every look
in there (even `ls`) mounts the snapshots on pve, and ZFS unmounts them
again after 5 minutes. When that happened every 15 minutes (backup-status,
until #180), pve's NFS server ended up answering "Stale file handle" for
every snapshot and the 2026-12-18 sync skipped OpenCloud's files. If
`offsite-cloud` is late: on docker-host, `ls /mnt/cloud/.zfs/snapshot/<date>/`;
if that says "Stale file handle", run `exportfs -f` on pve (clears the NFS
export cache; clients carry on) and re-run the sync.

**Restore:**

| Situation | Steps |
|---|---|
| File deleted or changed, within 14 days | Copy it from `/storage/cloud/.zfs/snapshot/<date>/users/…` on pve, upload it through OpenCloud |
| Older | `rclone copy jottacrypt:archive/cloud/<date>/<path>` (or `jottacrypt:cloud`), upload through OpenCloud |
| Pool lost | `rclone copy jottacrypt:cloud` on any machine (Jotta login + crypt password in the password manager), new OpenCloud, upload, recreate shares |
| Bad upgrade | Stop the stack; on pve `zfs rollback -r storage/cloud@<date>`; on docker-host replace `/srv/opencloud` with the same night's tarball (`tar -xzpf`, as root); deploy the previous image |

Never write into `/mnt/cloud` directly while OpenCloud runs.

**OneDrive import** (temporary): `onedrive-import` copies jarle's OneDrive
copy (`/mnt/backups/onedrive/jarle`) into his personal space every night at
04:00 (`compose/opencloud/onedrive-import.sh`). Skips `Bilder`, `SkyDrive
camera roll`, `Videoer` (in Immich); copies new and changed files, never
deletes, never overwrites a newer file in OpenCloud. Auth: OpenCloud app
token (6 months), Komodo secret `OPENCLOUD_IMPORT_RCLONE_PASS` (rclone-obscured). Run by hand:
`docker exec onedrive-import sh /scripts/onedrive-import.sh`. When OneDrive
is cancelled: remove the service, its secret, `compose/backup/onedrive.sh`
and its status row.

## Remote access (Tailscale)

`compose/tailscale` makes the docker VM a Tailscale **subnet router** for
`192.168.0.0/24` (reach anything on the LAN from a tailnet device) and an
**exit node** (send a phone's/laptop's internet traffic out through home).
IPv4 only - the LAN has no public IPv6.

Set up once, by the tailnet owner:

1. First start: `docker logs tailscale` shows a `https://login.tailscale.com/…`
   link - open it and log in. The login is kept in `/srv/tailscale`.
2. Admin console → Machines → `docker-host`: **Edit route settings** →
   approve `192.168.0.0/24` and "Use as exit node"; **⋯ → Disable key expiry**.
3. Admin console → DNS → split DNS `home.lan` → `192.168.0.240` (Pi-hole), so
   `*.home.lan` names work over Tailscale.

No router port forward is needed (NAT traversal).

**Samba forward for the cabin.** `compose/tailscale/serve/serve.json`
forwards docker-host's Tailscale address `100.82.192.66:445` to the NAS's
Samba (`192.168.0.220:445`). The cabin's Home Assistant backs up there
**without** accepting the `192.168.0.0/24` route, so an overlapping cabin
LAN can't break its local devices. The port exists only on the tailnet
address; the Tailscale ACL limits the cabin node to it, and a Samba user of
its own limits it to its folder (NFS has no login, so not NFS).
containerboot re-reads the file when it changes, without a restart.

Set up for the cabin (by hand, outside git):

- NAS (LXC 100): Samba user `cabin` (system user, no login) and share
  `Cabin` → `/mnt/shares/backups/homeassistant-cabin` (`valid users = cabin`,
  `hosts allow = 192.168.0.240`, hidden). Password in the password manager.
- Tailscale policy (admin console): `tag:cabin` may reach only
  `docker-host:445`; our own devices (`autogroup:member`) everything. The
  policy's `tests` check this on every save.
- Cabin HA, Tailscale app: `advertise_tags: [tag:cabin]`, `accept_routes`
  and `accept_dns` off, `userspace_networking` off. Network storage (Backup):
  Samba, server `100.82.192.66`, share `Cabin`, user `cabin`. Backup
  location: only this (OneDrive removed 2026-11-21). Only
  `automatic_backup_*.tar` counts for the status check; add-on update
  backups land in the same folder.

## MCP for AI agents

`compose/mcp` gives AI agents read-only access to metrics and logs through
the official VictoriaMetrics MCP servers. Grok Bot (xAI, hosted) is the
first user: it reaches them through its Tailscale plugin (from its own
tailnet, see below) and checks on its own that things are healthy.

| URL | Server | Data |
|---|---|---|
| `https://homelab-mcp.<tailnet>.ts.net/mcp` | mcp-victoriametrics | everything in VictoriaMetrics |
| `https://homelab-mcp.<tailnet>.ts.net:8443/mcp` | mcp-victorialogs | everything in VictoriaLogs (30 days) |

The servers only have query tools. They have no LAN ports; their own
Tailscale node `homelab-mcp` (`tag:mcp`, userspace, not a subnet router)
serves them over HTTPS. Note that logs and metrics read by an agent leave
the house to that agent's provider.

**Grok Bot lives in its own tailnet.** Its Tailscale plugin registers a new
device under whoever approves the connection, for every session, and the
device expires when the session ends. Tagging that device signs it out (the
plugin can't log in as a tagged device), so it can't be limited with a tag.
Instead:

- A separate tailnet for Grok: Tailscale login with a Google account that is
  **not** a user of `noocyte.github` (it must never be invited as a member;
  members get everything).
- `homelab-mcp` is shared to that account (Machines → `homelab-mcp` →
  Share), accepted while signed in with it. A shared-to user sees only the
  shared machine; in our tailnet its devices are `autogroup:shared`.
- When Grok's connect card asks, sign in with that account, never GitHub.

Tailscale policy of `noocyte.github` (admin console, by hand):

- `tagOwners`: `tag:mcp`, owned by the tailnet admin.
- A grant from `autogroup:shared` to `tag:mcp`, `tcp:443` and `tcp:8443`.
- DNS → **HTTPS Certificates** enabled (needed for Serve's HTTPS). The
  `homelab-mcp.<tailnet>.ts.net` name works from the shared tailnet too.

Check: `docker exec mcp-tailscale tailscale status` lists Grok's device as
`device-of-shared-to-user`; `docker exec tailscale tailscale status` (on
docker-host) must not list it at all.

Setup order: policy first (`tag:mcp` must exist before the node logs in),
then merge (Komodo deploys the `mcp` stack), then open the login link from
`docker logs mcp-tailscale`, then share the machine, then connect Grok Bot.

## Backup DNS (secondpi)

Two Pi-holes run the same `compose/pihole` stack from git: `pihole` on
docker-host (.240) and `pihole-secondpi` on **secondpi** (192.168.0.241,
Raspberry Pi 3 B+, Raspberry Pi OS / Debian 13). Same settings, lists and
local names, because the files are the same; nothing syncs between them at
runtime, and each keeps its own query log. Both exporters are scraped
(`192.168.0.241:9617` too). UniFi hands out both addresses as DNS servers.

secondpi is set up by hand once (not Flatcar, no Ignition):

1. Debian's Docker: `sudo apt install docker.io docker-compose`.
2. Komodo Periphery: copy `komodo/periphery/compose.yaml` to
   `/opt/komodo-periphery/` and add a `.env` with `SERVER_NAME=secondpi`
   and, on first start only, `ONBOARDING_KEY=<private key>` from Komodo →
   Settings → Onboarding keys. `sudo docker compose up -d`. Periphery
   connects out to Core (`ws://192.168.0.240:9120`) and creates the Server.
   Then remove the key from `.env`, restart, and delete the key in Komodo.
3. From then on Komodo deploys `pihole-secondpi` like any gitops stack.

The Pi-hole that came with the Pi's OS image (installed natively) was
removed on 2026-11-21 (files, cron jobs, `pihole` user, `pihole-meta` and its
dependencies); a copy of all its files is in
`~/pihole-native-full-backup-2026-11-21.tgz` on the Pi.

Logs: Vector 0.63.0 from the arm64 .deb (no repo added, so apt upgrades
don't touch it) forwards the journal and the containers to docker-host
(`secondpi/vector.yaml`, `host:secondpi`). The journal includes the kernel's
under-voltage warnings (the charger is marginal, hence `arm_freq=600` in
`/boot/firmware/config.txt`). The `vector` user needs the `docker` group to
read container logs, which is root-equivalent on the Pi. On the Pi:

```sh
cd /tmp && curl -fLO https://github.com/vectordotdev/vector/releases/download/v0.63.0/vector_0.63.0-1_arm64.deb
sudo apt-get install -y ./vector_0.63.0-1_arm64.deb && rm vector_0.63.0-1_arm64.deb
sudo usermod -aG docker vector
sudo tee /etc/vector/vector.yaml < vector.yaml >/dev/null
sudo systemctl enable --now vector
```

After a config change, copy the file again and `sudo systemctl restart vector`.

Metrics from the Pi itself: Debian's `prometheus-node-exporter` on :9100,
job `secondpi-node`. Installed without recommends
(`sudo apt-get install --no-install-recommends prometheus-node-exporter`);
the recommended collectors would pull in IPMI, SNMP and smartmontools, which
a Pi has no use for, so there is no pending-apt-updates metric here. Useful
series: `node_hwmon_temp_celsius{job="secondpi-node"}`,
`node_hwmon_in_lcrit_alarm_volts{job="secondpi-node"}` (1 = under-voltage
right now), `node_filesystem_avail_bytes{job="secondpi-node",mountpoint="/"}`.

## House mode, Borte and God natt (KNX)

Everything here lives in Home Assistant and on the KNX bus; nothing is in
this repo. The rule: a button in HA sends the same KNX signal as the wall
panel, and every effect hangs off what appears on the bus, so panel and HA
button always do the same thing.

**Shared by Borte and God natt.** Both make the entrance panel (1.1.30) send
0 on 1/0/3 and lock the front door via 1/2/31. On 1/0/3 = 0:

- the KNX actuators switch their own lights off;
- *Lys av ved Borte / God natt* (`automation.borte_knapp`) turns on
  `scene.stua_av` and `scene.kjellerstua_av` and turns off an explicit list
  of non-KNX lights (no "all except"); add new lights to that list;
- *Garasjelys hold på* switches "Keep the lights on" for the garage off.

**Borte only.** Loxone sends scene 7 on 1/0/0 and does its own house-wide
actions. *Husmodus: følg Hjemme/Borte/Ferie fra KNX* sets
`input_select.husmodus` from the bus: scene 6 = Hjemme, scene 7 = Borte,
scene 7 plus frost (3/1/12 = 1) = Ferie. HA never sets the mode on its own.
The HA button *Borte* presses the Loxone `button.borte` (HA's own `knx.send`
would not produce a `knx_event`, so `husmodus` would not follow).

**God natt only.** 5 on 2/2/110 (bedroom panel, or the HA button, which sends
exactly that). It puts both heat pumps in night mode (see Heat pumps);
`husmodus` stays Hjemme.

**Coming home.** *Husmodus: noen kom hjem → Hjemme*: in Borte, if the front
or terrace door opens and there is motion inside within 5 min, HA presses
the Loxone `button.hjemme`. Loxone then sends scene 6, so the house mode
changes on the bus and `husmodus` follows like after a panel press. Doors are
ignored for the first 10 min after the mode changed (leaving the house). In
Ferie HA only sends a phone notification with a Hjemme button.

### Garage light (KNX detector 1.1.10)

The B.E.G. RC-Plus-Next-KNX in the garage switches the light itself: output
1/1/27 is linked to the relay channel (as is 2/4/0). ETS settings: run-on
15 min, brightness setpoint 1200 lx (the maximum; the detector has no
"ignore daylight" option, and it is indoors), on telegram at every
detection, lock on 1 with "lock and send ON", unlock sends OFF.

- `light.garasje_lys` writes 2/4/0 and reads its state from 1/1/27.
- **Keep the lights on** (`input_boolean.garage_lights`) locks the detector
  via 1/1/110: light on and held. Off after 6 h, on Borte and on God natt.
  Unlocking sends OFF; motion turns it straight back on if someone is there.
- **External motion** 1/1/31: the outdoor Hue sensors and the Tesla coming
  within 30 of home send 1, which starts the detector's 15 min.

ETS6 runs in the Windows VM on the desktop. The Loxone Miniserver is the
only KNX/IP interface and has one tunnel, so disable HA's KNX integration
while ETS is connected. Partial download to 1.1.10 fails ("protected or
non-existent memory block"); use *Download application*.

## Heat pumps (Varmepumper)

Both air-to-air heat pumps are controlled over Sensibo (IR). The logic is the
blueprint `homeassistant/blueprints/varmepumpe.yaml`; everything else lives in
Home Assistant. Both Loft (Fujitsu, `climate.loft`) and Stue (Daikin,
`climate.stua_2`) run on it.

What the blueprint does:

- **Room decides heat or cool** (season `Auto`): heat below the heat
  setpoint; switch to cool only after the room has been above the cooling
  threshold for 15 min, then cool to the cooling setpoint. Back to heat after
  15 min below the heat setpoint. The season select can force `Varme` or
  `Kjøling`.
- **Setpoints**: day/night base values from a schedule helper (on = day).
  Optional "Natt nå" input_booleans force the night values while one is on;
  the blueprint switches them off when the schedule next turns to day. Here
  both pumps' `input_boolean.varmepumpe_<rom>_god_natt` are switched on by
  God natt on the bus (2/2/110 = 5, bedroom panel or the HA button).
  `husmodus` Borte/Ferie applies an offset (helpers show it as negative, the
  sign is ignored): subtracted from heat, added to cool and threshold.
- **Door open** 3 min → 12 °C (heat) / 30 °C (cool); closed 1 min → normal.
- **Party**: forces cool to the party temperature; switching it on sets the
  end time 4 h ahead (adjustable), switches itself off at the end time.
- **Correction**: sends setpoint + (unit's own reading − room), rounded, so
  the room and not the unit's ceiling sensor reaches the setpoint. A feedback
  term then moves the setpoint against the room's error: outside a 0.3 °C
  deadband, the excess × gain (default 1) is subtracted when the room is too
  warm and added when it is too cold. The sensor offset alone let the Loft
  sit 0.5–1.5 °C above target. The total is capped at ±3 °C.
- **Never sends `off`**, but leaves the unit alone while it is off and
  notifies after 30 min, then every 2 h (button "Ja, med vilje" stops it).
  **Pause** makes it hands-off while the unit runs; reminder after 24 h.
- Status line in an `input_text`, e.g. `Varme 21.0 °C (sendt 22.0) · Dag · Hjemme`.
  Test mode sends nothing and writes "would set …" to the logbook.

Per heat pump in HA: a mean sensor group for room temperature, optionally a
binary sensor group for doors, a schedule, helpers `varmepumpe_<rom>_*`
(setpoints, offsets, season, party, party end, pause, status) and an
automation from the blueprint. Add sensors or doors by editing the group.

The Sensibo can't see the Loft remote, so HA does not notice an `off` from
the remote, and the next command (IR always sends the full state) turns the
unit back on. Switch off in HA or the Sensibo app; set Pause before a
technician uses the remote.

Updating: merge, then HA → Blueprints → Varmepumpe → Re-import.

## Loxone Config (on the desktop)

The Miniserver (Gen1, firmware 16.1.11.6) is programmed with Loxone Config
16.1.11.6 running under Wine in the container `ghcr.io/lian/docker-loxone-config`
on the desktop (rootless Podman), shown in the browser at
<http://127.0.0.1:5800>. Use exactly 16.1.11.6: a newer Config offers to
update the Miniserver firmware. Say no to any update prompt.

Start it with `podman start loxone-config` and stop it with
`podman stop loxone-config` (*desktop*); it doesn't start by itself. Close
Config in the browser first if you have unsaved changes. To create it again:

```bash
podman run -d --name loxone-config \
  --network pasta:-a,10.0.2.100,-n,24,-g,10.0.2.2 \
  -p 127.0.0.1:5800:5800 \
  -e USER_ID=0 -e GROUP_ID=0 -e HOME=/config/ -e WINEPREFIX=/config/wine \
  -e XLANG=en -e TZ=Europe/Oslo -e DISPLAY_WIDTH=1920 -e DISPLAY_HEIGHT=1080 \
  -v ~/loxone-config/config:/config:rw,Z \
  ghcr.io/lian/docker-loxone-config:main
```

- **Network:** the explicit pasta address is needed. With the default, the
  container copies the desktop's `noprefixroute` addresses (Wi-Fi and `br0`
  on the same subnet) and ends up with no IPv4 route, so Config can't reach
  the Miniserver. Connect by IP; the network search doesn't work.
- **Files:** `C:` is `~/loxone-config/config/wine/drive_c`. Projects saved
  to `C:\users\root\Documents` are in `.../drive_c/users/root/Documents`.
  "Save in Miniserver" also overwrites the open project file, so make a copy
  under a new name before changing anything.
- **First start / reinstall:** with `LoxoneConfigSetup.exe` (16.1.11.6) in
  `~/loxone-config/config` and no `wine/` folder, the container builds a new
  Wine prefix and runs the installer. winetricks can't download `gdiplus`
  (the Windows Update host doesn't resolve); Config runs without it.
- "Save in Miniserver" restarts the Miniserver (about a minute; Loxone lights
  and logic pause).

### District heating meter

The district heating meter was replaced on 2026-12-10 and the new one sends
no pulses to Loxone, so HA no longer tracks heat use. The Utility Meter
"kWh" on page SENTRALT (input I3 "Puls Vann") is still in Loxone, unused;
its HA entities `sensor.fjernvarme_energi` and `sensor.fjernvarme_effekt`
are disabled.

### Bathroom floor heating (Bad 1 and Bad 2)

Only Bad 1 and Bad 2 have water floor heating, on district heating (Solør
Bioenergi). The floor supply temperature is set by hand on the TC200 mixing
valve by the pump (exercise it a few times a year). Each loop has a Danfoss
TWA-K NC 24 V actuator on the TECE manifold, switched by Loxone. The left
loop (actuator 1) is Bad 1 and the right loop (actuator 2) is Bad 2; the
label on the cabinet wall has them the wrong way round. On the flow meters
a float at the top means the loop is closed. The actuators take 3–5 minutes
to open or close.

Loxone page "BAD 1.ETG OG 2.ETG": Comfort → Analog Memory (comfort or
standby setpoint) → Add "Ekstra Varme" → Greater than the floor sensor →
valve. Setpoints are constants: comfort 27 °C (Bad 1) and 29 °C (Bad 2),
standby 23 °C. The Analog Memory blocks only load a setpoint when Comfort
changes, so they have "Remanence input" on; without it a Miniserver restart
leaves both valves closed until Comfort is toggled.

Two HA automations:

- **Bad gulvvarme: hold Comfort på** keeps Comfort on for both bathrooms
  at all times (the slab is too slow for day/night or Away setbacks). It
  turns Comfort back on 5 s after anything switches it off, which also
  reloads the setpoints.
- **Bad gulvvarme: Ekstra Varme etter utetemperatur** sets Ekstra Varme
  (0–3) for both at 05:00 and 17:00 from `sensor.utetemperatur_snitt_24t`,
  a statistics helper with the 24 h time-weighted average of
  `sensor.utetemperatur`: below 2 °C +3, 2–6 °C +2, 6–10 °C +1, above
  10 °C 0. It changes step only when the average is 1 °C past a boundary.

## Not managed here (yet)

- `compose/immich/` runs on VM 102 (`plex-enc`), deployed by hand.
- Proxmox host: set up by hand; what was changed, and its backups, are in
  `proxmox/README.md`. UniFi (see issue #7).
