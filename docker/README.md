# palwarden in Docker

An **all-in-one image** for Palworld: one artifact that can either **run the
dedicated server itself** (self-contained) or **manage/monitor an existing
server** elsewhere. Which role it plays is chosen at runtime, not at build time.

This is the supported deployment. See [the test tiers](../docs/tools.md#test-tiers)
for unit, container, and real-game coverage.

## Process model

`s6-overlay` is PID 1 (as root) and supervises the services below. Workloads run
unprivileged as `steam` (uid/gid 1000) — except the memory watchdog, the update
checker, the job worker and the scheduled-backup tick, which run as root because
cycling the server's s6 service (or writing the root-owned backups directory)
requires it. Which services run is decided at start by the entrypoint
from `PALWARDEN_MODE` + config:

| Service | embedded | external | Runs as | Needs |
|---------|:---:|:---:|:---:|-------|
| `palworld-server` | ✅ | — | steam | game volume |
| `config-webui` | ✅ | — | steam | — |
| `jobd` (job worker) | ✅ | — | root | — |
| `fps-sample` (telemetry) | ✅ | ✅ | steam | `ADMIN_PASSWORD` + reachable REST API |
| `memory-watch` (watchdog) | ✅ | — | root | — |
| `daily-report` | ✅ | ✅ | steam | `DISCORD_WEBHOOK` |
| `update-check` (auto-update) | ✅ | — | root | `UPDATE_CHECK=true` |
| `public-info-watch` | ✅ | — | steam | `PUBLIC_HOSTNAME` |
| `service-events` (crash watchdog) | ✅ | — | steam | — |
| `backup-auto` (scheduled backups) | ✅ | — | root | — |
| `wake-api` (Discord `/wake` daemon) | opt-in¹ | —² | steam | `compose.discord.yaml` overlay |

¹ Enabled only by including `compose.discord.yaml` (`PALWARDEN_WAKE_ENABLED=true`);
without it there is no listener and no admission state. ² External mode refuses
to start with wake enabled — the daemon serves only its own container's
lifecycle. See [Discord `/wake` sidecar](#discord-wake-sidecar-optional).

`backup-auto` is enabled on every embedded boot and is **not** gated on a
`BACKUP_*` variable: whether a backup actually happens is decided per tick by
`palworld-backups`, from **`/var/lib/palworld/backup.env`** (the `palwarden-state`
volume). That is what lets the Backups
page switch scheduled backups off and on with nothing to restart. It runs as root
because `/opt/palworld/backups` is root-owned and the tool reads the whole world
tree. `BACKUP_TICK_SECONDS` (default 900) is the tick, not the backup interval.

The game is supervised directly by s6. Game-only `palworld-graceful-stop` and
`palworld-graceful-restart` save over local REST and request a timed shutdown
(default notice: 30 seconds). They skip the countdown when the game is already
asleep and use SIGINT if REST is unavailable before requesting shutdown. See
[graceful stop and restart](../docs/tools.md#palworld-graceful-stop) for limits
and failure behavior. Stopping the **container** is a separate path below.

### Graceful shutdown (saves the world)

Stopping the container gracefully stops the **palworld-server** service first:
s6 sends it SIGINT, Palworld saves the world and exits, then the container
finishes shutting down. The server is given up to ~115s to save (its
`timeout-kill`), so **give the stop enough time**:

```bash
docker compose down        # uses stop_grace_period: 120s (recommended)
# or, for a raw container:
docker stop --time 120 palwarden
```

Plain `docker stop` (Docker's **10s** default) is only safe if the world saves
in under ~10s; for anything larger it may cut the save short. Compose is
configured with a 120s grace, so `docker compose down/stop` is the safe path.

### Does Palworld overwrite managed config?

Short answer: **it rewrites the files but preserves your values**, so palwarden
does not lock anything.

Measured against a real server (**v1.0.1.100619**, empty world, 4 restarts) with
both config files mutable: every custom value survived, all 119
`PalWorldSettings.ini` keys were retained, and the REST API kept answering — so
the server genuinely read and honoured the file. The game *does* normalise the
files once (`PalWorldSettings.ini` reformatted, `Engine.ini` expanded with
Unreal's own sections around our values), after which the contents are stable.

Two related quirks worth knowing:

* A config containing **only default values** is truncated to a single newline on
  first start — Unreal writes only non-defaults. Harmless, but it looks like your
  config was wiped.
* Because the game rewrites values in its own format, drift checks must compare
  *semantically* — `palworld-engine-config status --check` normalises both sides
  (so `True` == `1` and `60.000000` == `60`) instead of comparing raw text.

An earlier version of palwarden left these files immutable (`chattr +i`). That is
gone: it was unnecessary, needed `CAP_LINUX_IMMUTABLE` plus e2fsprogs, and an
immutable file blocks `docker compose down -v`.

### The web UI's privilege split

`config-webui` parses HTTP but has no privilege; `jobd` has root but no network
input. The web UI can only *write* a job file into `/var/lib/palworld/jobs`;
`jobd` re-validates it against its own allowlist and runs it. Both are enabled
together in embedded mode — with `jobd` down, queued actions simply never run.
See [`../docs/architecture.md`](../docs/architecture.md) for the boundary and
[`../docs/palworld-service-runbook.md`](../docs/palworld-service-runbook.md) for
recovery.

```bash
docker compose exec palwarden s6-svstat /run/service/jobd   # state + uptime
docker compose exec palwarden s6-svc -r /run/service/jobd   # restart it
docker compose logs palwarden                               # its stderr lands here
```

### In-container command adapters

The image installs two adapters ahead of system utilities on PATH. They do not
require or communicate with a host service manager:

- **`systemctl`** → s6/cgroup: `is-active`, `is-enabled`, `MemoryCurrent`/
  `MainPID`, `start`/`stop`/`restart` map to `s6-svc`/`s6-svstat`.
- **`sudo`** → passthrough (workloads already run as the owning user).

## The two modes

| | `embedded` | `external` |
|---|-----------|-----------|
| **Runs** | server + web UI + telemetry | telemetry only, targeting your server |
| **Game files** | Docker volume | none |
| **Toggle** | `COMPOSE_PROFILES=embedded` | `COMPOSE_PROFILES=external` + `PALWORLD_TARGET_HOST` |

Both come from the **same image**; the mode is a runtime env var.

## Credentials & notifications

The tooling talks to the Palworld REST API, which authenticates with
**`ADMIN_PASSWORD`** (HTTP Basic, user `admin`). Set it in `.env`:

- `ADMIN_PASSWORD` — enables telemetry/management. Blank ⇒ tooling disabled.
- `DISCORD_WEBHOOK` — optional, for notifications/reports.

Rendered to `/etc/palworld/{settings,notify}.env` (mode 0600, owned `steam`) at
start — **never baked into the image**. For **embedded**, setting
`ADMIN_PASSWORD` also **enables the REST API in the server's own
`PalWorldSettings.ini`** on boot (via `palworld-config-apply-env`), so telemetry
works with no hand-editing.

### Server settings (embedded)

Any `PALWORLD_CFG_<KEY>` in your `.env` is applied to `PalWorldSettings.ini`
before the server starts — e.g. `PALWORLD_CFG_SERVER_NAME`,
`PALWORLD_CFG_MAX_PLAYERS`, `PALWORLD_CFG_SERVER_PASSWORD`. See
[`.env.example`](.env.example). Compose passes `.env` into the container
(`env_file`) as well as using it for interpolation, which is what makes these
open-ended keys work — setting them only in your shell will *not* reach the
container.

## Quick start — embedded (self-contained server)

> [!WARNING]
> **Upgrading an existing stack from a release before the backups volume? STOP —
> do this first.** Those releases kept `/opt/palworld/backups`,
> `/opt/palworld/config-snapshots` and `/opt/palworld/config-backups` in the
> container's **writable layer**. The first `up` on the new image recreates the
> container, deletes that layer, and mounts empty volumes in its place: **every
> existing archive and snapshot is gone**, with nothing left to recover from once
> the old container is removed. Copy them out **before** you run any `up`,
> `down` or `--force-recreate` — see
> [Upgrading from a pre-volume image](#upgrading-from-a-pre-volume-image-do-this-before-the-first-up).
> A fresh install is unaffected.

```bash
cd docker
cp .env.example .env          # set ADMIN_PASSWORD (+ DISCORD_WEBHOOK) if wanted
COMPOSE_PROFILES=embedded docker compose up -d --build
docker compose logs -f palwarden
```

Players connect on `UDP 8211`. Stop gracefully with
`docker compose down` (server saves via SIGINT).

The config web UI is published to `127.0.0.1:8088` and **requires Basic auth on all paths** — the dashboard is at `/` and the vendored editors (like `PalWorldSettingsEditor.html`) are accessible by their filenames. Credentials are generated on first start; read them with:

```bash
docker compose exec palwarden cat /etc/palworld/webui.env
```

**Publishing beyond loopback** (a `ports: !override` mapping to a routable
address) is an operator opt-in, but the mutation origin guard is loopback-only
by default: reads keep working while every save/button returns `403 cross-origin
request refused`. Set `PALWARDEN_WEBUI_ORIGIN_HOSTS` in `.env` to a
comma-separated list of the exact hostnames/IPs operators type in the URL (the
same value as the browser's Origin host; ports and case are ignored) and
recreate the container. The 403 detail names this knob when the refused Origin
is the address the page was served from. Prefer a tunnel or a TLS proxy where
possible — plain HTTP + one password on a public address is its own risk.

There are two secrets in that file. `WEBUI_PASSWORD` gets you the page;
`WEBUI_TOKEN` is a CSRF safeguard every *mutating* request must send in the
`X-Palwarden-Token` header (the editor's Save buttons prompt for it once per
tab). Basic auth alone is refused with `403` on mutations by design.

**Credential persistence**: `/etc/palworld` is not a volume, so credentials regenerate when the container is recreated (e.g. `docker compose up --build`). Set `WEBUI_USER` / `WEBUI_PASSWORD` / `WEBUI_TOKEN` in `.env` if you want stable credentials across container rebuilds — **all three**. Pinning only the password leaves the token regenerating, which loads a working page on which every button 403s.

## Quick start — external (monitor an existing server)

```bash
cd docker
cp .env.example .env
#   PALWORLD_TARGET_HOST=<your server host/IP>
#   ADMIN_PASSWORD=<its REST admin password>
COMPOSE_PROFILES=external docker compose up -d --build
docker compose exec palwarden-external palworld-fps report --window 60m
```

The container samples the remote server's REST API on `FPS_SAMPLE_INTERVAL`
(default 15s) into a persistent `palwarden-state` volume. Your server must have
its REST API enabled and reachable by the container (private network / tunnel —
never the public Internet).

## Volumes

> [!WARNING]
> **Before upgrading an embedded install to managed releases**, stop the
> old container cleanly and keep a matched, offline copy of gamefiles, saves,
> backups, and ops. Keep the existing mounts attached for migration. Allow
> space for the active and retained releases, a fresh staged download,
> Steam cache and temporary files, saves, and backups.
>
> **Do not downgrade to a pre-managed image on the migrated mounts.** The
> old launcher ignores the managed release pointer and journal and can open
> the current world using stale legacy binaries. The old restore tools also
> reject new archives containing provenance metadata. Use
> [paired game and save rollback](../docs/tools.md#palworld-rollback) with
> a compatible managed image. If returning to a pre-managed image is
> necessary, verify recovery from the matched pre-upgrade snapshot in an
> isolated instance first; preserve the migrated data separately.

| Volume | Mounted at | Holds |
|--------|-----------|-------|
| `palworld-server` | `/opt/palworld/server` | Game install (embedded) |
| `palworld-saved` | `/opt/palworld/server/Pal/Saved` | Worlds + config (embedded) |
| `palwarden-state` | `/var/lib/palworld` | `metrics.sqlite3` telemetry, the job queue, upload staging, `backup.env` (the backup schedule) (both modes) |
| `palwarden-backups` | `/opt/palworld/backups` | World-save archives (embedded) |
| `palwarden-config-snapshots` | `/opt/palworld/config-snapshots` | Config snapshots / rollback material (embedded) |
| `palwarden-config-backups` | `/opt/palworld/config-backups` | `Engine.ini` pre-rollback copies (embedded) |
| `palwarden-ops` | `/var/lib/palwarden-ops` | Idle/knock ops file, knock cooldown, lifecycle state marker (embedded) |
| `palwarden-wake-socket` | `/run/palwarden-wake` (main RW, `wake-bot` RO) | The Discord `/wake` Unix socket + daemon lock only (overlay opt-in) |
| `palwarden-wake-secret` | `/run/secrets` (main, RO) | Main's copy of the wake secret (overlay opt-in) |
| `palwarden-bot-secret` | `/run/secrets` (`wake-bot`, RO) | Bot's copies of the wake secret + Discord token (overlay opt-in) |

`palwarden-backups` is deliberately its own volume and **not** a directory inside
`palworld-saved`: a backup has to outlive the thing it backs up, and anything left
in the container's writable layer is destroyed by a plain
`docker compose up --force-recreate`. Docker seeds a fresh named volume from the
image path, which is pre-created root-owned `0755` — the ownership
`palworld-backup` and `palworld-restore` both require — so it never needs a
runtime `chown`. `docker compose down -v` deletes your backups along with
everything else; copy them off the host (the Backups page's download button, or
`docker cp`) before you do that.

`palwarden-ops` has a different privilege shape from every volume above, which is
why it is not inside `palwarden-state`: the image pre-creates it **root:steam
0750** (fresh volumes inherit that), the ops file is written **root:steam 0640**
by the root entrypoint/jobd — the steam web UI reads it through the group — and
the knock cooldown and lifecycle marker stay root-only. Nothing chowns it at
runtime. A `force-recreate` with this volume keeps everything the idle/knock
browser panel saved (settings, token, cooldown). A fresh installation seeds
settings from Compose. **Do not delete the ops volume from an existing
managed install**: doing so removes lifecycle evidence and blocks normal
boot. It is not a reset or rollback mechanism for that installation.

**`/opt/palworld` as a whole is *not* persisted** — only the paths named in
the table above are. `/opt/palworld/restore-scratch` and `/opt/palworld/tools`
live in the writable layer and are recreated on every start, which is correct:
the web root ships in the image, and the scratch directory holds one archive only
for the duration of a single **`palworld-restore --restore`** (not `--import`,
which copies into the backups volume). It does mean a restore needs room for a
whole compressed archive — up to `PALWARDEN_RESTORE_MAX_BYTES`, **8 GiB** — in the
container's **unvolumed writable layer**, i.e. in Docker's storage, not on any
volume you sized for saves. The copy is deleted on both success and failure. The
two config directories got volumes of their
own because they are recovery material with the same exposure as the backups —
`config-snapshots` is what you roll a bad config change back from, and a recreate
is exactly when you want it.

Bind mounts work too; match host ownership to `steam` (uid/gid **1000**).

### Upgrading from a pre-volume image (do this BEFORE the first `up`)

Releases before the backups volume kept `/opt/palworld/backups` in the
container's **writable layer**. `git pull && docker compose up -d` recreates the
container, which deletes that layer, and the new empty `palwarden-backups` volume
takes its place — **every existing archive is gone**, with nothing to recover
from once the old container is removed. The same applies to
`/opt/palworld/config-snapshots` and `/opt/palworld/config-backups`.

While the **old** container still exists (before any `up`, `down` or
`--force-recreate` on the new image):

```bash
cd docker
docker compose cp palwarden:/opt/palworld/backups ./backups-migrate
docker compose cp palwarden:/opt/palworld/config-snapshots ./snapshots-migrate
docker compose cp palwarden:/opt/palworld/config-backups ./config-backups-migrate
```

Then bring the new image up and copy everything back into the volumes:

```bash
COMPOSE_PROFILES=embedded docker compose up -d --build
docker compose cp ./backups-migrate/. palwarden:/opt/palworld/backups
docker compose cp ./snapshots-migrate/. palwarden:/opt/palworld/config-snapshots
docker compose cp ./config-backups-migrate/. palwarden:/opt/palworld/config-backups
docker compose exec palwarden chown root:root /opt/palworld/backups
docker compose exec palwarden chmod 0755 /opt/palworld/backups
docker compose exec palwarden stat -c '%U %G %a %n' /opt/palworld/backups   # root root 755
```

Only the **directory's** ownership matters: root-owned `0755` is what stops the
unprivileged web process substituting an archive, and `palworld-restore` refuses
outright when it is wrong, so a mistake there is a clean refusal rather than a bad
restore. Do **not** check the archives themselves against one owner — the mix is
by design. `palworld-backup` hands each archive it writes to `steam`, while an
archive promoted by `palworld-restore --import` is left `root:root 0644`; both
download, prune and restore identically, because every reader either runs as root
or only needs the world-readable bit. The three destination directories are
pre-created with the right ownership in the image, so a fresh volume inherits it —
copy files *into* them, and never recursively `chown` a mounted volume.

If you have already upgraded and the archives are gone, the container says so on
start: `WARNING: /opt/palworld/backups is empty but this world already has
saves`.

## Security notes

- The REST API (`8212/tcp`) is **not** published to the host; the web UI is
  published to `127.0.0.1` only.
- Secrets are rendered at runtime from env; `.env`, `settings.env`, `notify.env`
  are git-ignored and never in the image.
- Workloads run non-root (`steam`); s6 is PID 1 root only to supervise, plus the
  three services the table above marks root.
- Web UI access is **not** a security boundary against reading `ADMIN_PASSWORD`:
  the editors preload the live `PalWorldSettings.ini` over `GET /current/...`, so
  anyone who can log into the UI can read it in cleartext. See the security note
  in [`../docs/architecture.md`](../docs/architecture.md).

## Configuration reference

`.env` (see [`.env.example`](.env.example)): `COMPOSE_PROFILES`,
`PALWARDEN_MODE`, `UPDATE_ON_START`, `PALWORLD_GAME_PORT`, `WEBUI_PORT`,
`ADMIN_PASSWORD`, `DISCORD_WEBHOOK`, `WEBUI_USER`, `WEBUI_PASSWORD`,
`WEBUI_TOKEN`, `FPS_SAMPLE_INTERVAL`, `FPS_RETENTION_DAYS`,
`PLAYER_STATS_INTERVAL` (seconds between save-derived stats refreshes,
default 60; embedded mode only — build with `WITH_PLAYER_STATS=false` for a
leaner image whose Players page reports stats as unavailable),
`PALWORLD_TARGET_HOST`, `PALWORLD_REST_PORT`, `BACKUP_ENABLED`,
`BACKUP_INTERVAL_HOURS`, `BACKUP_RETENTION_DAYS`, `BACKUP_KEEP_MIN`,
`BACKUP_TICK_SECONDS`.

The four `BACKUP_*` schedule variables **seed `/var/lib/palworld/backup.env` if it
does not exist yet**. The Backups page rewrites that file when the operator saves
the schedule form, so re-rendering it on every start would revert their change —
and the file is on the `palwarden-state` volume rather than in `/etc/palworld`
(which is *not* persisted here) for exactly that reason: on the writable layer, a
recreate reverted the saved schedule and the next prune then ran with the reverted
retention. `PALWORLD_BACKUP_SCHEDULE` names the path.
`BACKUP_TICK_SECONDS` is read from the environment on every start because it is
this container's tick, not part of the schedule.

Coming from a release that kept the schedule in `/etc/palworld`: the entrypoint
copies an existing `/etc/palworld/backup.env` onto the volume once (before it would
seed a new one) and logs that it did — which covers the case where `/etc/palworld`
was bind-mounted or otherwise survived. A schedule that only ever lived in the
writable layer is deleted with it by the recreate, and the file is re-seeded from
the `BACKUP_*` values in your `.env`; check it with
`docker compose exec palwarden palworld-backups --show-schedule` after upgrading.
That reverting-schedule bug is exactly why the file moved.

To re-seed from `.env`, delete the file and restart the stack:

```bash
docker compose exec palwarden rm /var/lib/palworld/backup.env
docker compose restart palwarden
docker compose exec palwarden palworld-backups --show-schedule   # what the tick will do
```

### Idle shutdown & knock wake

`IDLE_TIMEOUT`, `IDLE_CHECK_INTERVAL`, `KNOCK_ENABLED`, `KNOCK_COOLDOWN`,
`KNOCK_TOKEN` are **seeds, not settings**: the entrypoint writes the complete
validated file to `/var/lib/palwarden-ops/palwarden.env` **only if it is absent**
(even when every value is a default), and never re-renders it. The browser panel
("Idle shutdown & knock wake" on the web UI) owns the file afterwards, and edits
apply **live** where the corresponding helper is available. Both idle shutdown
and UDP knock are **off by default**. Opt in to idle shutdown only after the
telemetry page shows healthy empty observations. Discord wake disables the UDP
listener even if the saved knock setting is on; it does not rewrite that setting.

The knock listener binds the **internal** game port (8211/udp — the same port the
server itself uses; only one of the two ever holds it). `PALWORLD_GAME_PORT`
remaps the **host** side of that mapping; the internal port is not configurable.
An empty `KNOCK_TOKEN` is an open doorbell: any UDP packet on the published port
wakes the server. A token is a shared secret, not encryption and not replay
protection. No token is ever baked into the image or logged.

Every successful wake stamps a cooldown (`KNOCK_COOLDOWN`, default 600s) *before*
starting, and all three wake paths — a UDP knock, `palworld-knock wake`, and the
`server_wake` job — no-op inside that window. An ordinary administrative start
(`docker compose start`, the shim) is the deliberate override and does not consult
it; never reach for raw root `s6-svc` commands as a maintenance procedure next to
the tooling — they bypass the lifecycle lock the rest of the system cooperates
under. Idle eligibility likewise runs on positive evidence only: the last players
observation must be at most 60 seconds old (fixed in v1) and the observed-empty
interval must cover the full `IDLE_TIMEOUT`, plus a final empty-players check
under the lifecycle lock. The full lifecycle protocol, bypass boundaries, error
recovery and the remaining join race are in the service runbook,
[§17](../docs/palworld-service-runbook.md#17-idle-shutdown-and-knock-wake).

To re-seed from `.env`, delete the file and restart:

```bash
docker compose exec palwarden rm /var/lib/palwarden-ops/palwarden.env
docker compose restart palwarden
```

### Discord `/wake` sidecar (optional)

For a released install, use the
[pull-only Discord setup](../docs/discord-bot-setup.md#pull-only-setup-from-the-quick-start):
the front-page quick-start Compose file plus the two Discord overlays,
with `PALWARDEN_VERSION=latest` tracking both public stable images, or a
shared version such as `1.0.0` to pin the pair. The
`docker/compose.yaml` in a checkout is the source-build base, not the
base file for that pull-only recipe.

Including `compose.discord.yaml` is the opt-in — a second container
(`wake-bot`, hash-pinned `discord.py` 2.7.1, uid 10001, read-only rootfs,
outbound-only on a bot-private bridge) plus the embedded `wake-api` daemon.
Players in **one configured guild** run a private `/wake` slash command; the
bot submits one scoped wake request over a dedicated Unix socket, and the
existing lifecycle-locked `server_wake` job path starts the **stopped game
service**. It cannot power a host/VM or start a stopped container — the main
container and control plane must be running.

Setup, secret provisioning (owner-pinned 0600 file copies; the Discord token
never reaches the main container), command registration, cooldowns, the
disable/rollback runbook and the offline receipt-recovery procedure are all in
[`../docs/discord-bot-setup.md`](../docs/discord-bot-setup.md). Two things
worth knowing here: **recreating the main service restarts the game**, so
full disable/rollback is planned maintenance (stopping only `wake-bot` is
not); and **never `down -v`** as a rollback — receipts, quotas and world
saves live in named volumes.

### Upgrading and rolling back

Keep idle **off across an upgrade** (the default): the telemetry page should show
healthy empty observations before you opt in. Rolling the feature back is a panel
edit — idle timeout 0, knock disabled — not a volume operation. **Never delete the
`palwarden-ops` volume as routine rollback**: it holds the saved config, the
cooldown and the lifecycle state, and recreating it resets all three (the `.env`
seeds re-apply on the next start). Saves live elsewhere and are never part of this
feature's rollback.

## Image internals

- Base `cm2network/steamcmd`; supervisor `s6-overlay` v3; services in
  [`s6-rc.d/`](s6-rc.d/) selected at runtime via the s6 `user` bundle.
- Periodic jobs use [`palwarden-run-periodic`](palwarden-run-periodic) (a small
  run-sleep loop).
- The sampler reaches the API via `palworld-api`, which now honors
  `REST_API_HOST` (defaults to localhost).
