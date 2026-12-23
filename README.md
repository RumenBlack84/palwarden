# Palwarden

[![CI](https://github.com/RumenBlack84/palwarden/actions/workflows/ci.yml/badge.svg)](https://github.com/RumenBlack84/palwarden/actions/workflows/ci.yml)  
[![Release](https://github.com/RumenBlack84/palwarden/actions/workflows/release.yml/badge.svg)](https://github.com/RumenBlack84/palwarden/actions/workflows/release.yml)  
[![Latest release](https://img.shields.io/github/v/release/RumenBlack84/palwarden?sort=semver)](https://github.com/RumenBlack84/palwarden/releases)  
[![License: AGPL v3](https://img.shields.io/badge/License-AGPL_v3-blue.svg)](LICENSE)

> **AI disclosure:** AI assistants helped draft designs, write code and tests,
> and review changes. The maintainer directs the work and makes release
> decisions. For larger changes, we review the design and implementation plan
> separately, run unit and Docker integration tests in CI, and use disposable
> real-game tests for behavior a stub can't prove. See [how we develop and test Palwarden](docs/development.md).

## What Palwarden does

**Host a Palworld dedicated server without doing every admin task by hand.**
Palwarden is self-hosted: you bring a Docker host, and Palwarden gives you a
browser dashboard and tools to keep your world running.

- **Spend less time on maintenance.** Edit settings from the dashboard, schedule
  backups, restore a world when needed, and let Palwarden install game updates
  with player notice and a graceful save and restart. [Docker guide](docker/README.md)
- **Find out when performance changed.** A local SQLite database keeps server FPS,
  player counts, and maintenance events. Use dashboard graphs and before/after
  comparisons to see whether a slowdown started after a change. [Telemetry and reporting](docs/tools.md#telemetry--reporting)
- **Get updates in Discord.** An optional webhook delivers daily health reports
  with performance graphs, plus maintenance notifications. [Discord notifications](docker/README.md#credentials--notifications)
- **Let the server sleep until friends want to play.** Palwarden can stop an empty
  server, and an optional Discord bot lets players bring it back with `/wake`.
  [Idle shutdown guide](docker/README.md#idle-shutdown--knock-wake) · [Discord bot setup](docs/discord-bot-setup.md)

**Palwarden 1.x is stable and Docker-only.** See the
[latest stable release](https://github.com/RumenBlack84/palwarden/releases/latest)
for release notes. Maintainers: see [numbered publication and stable promotion](docs/release-promotion.md)
for the separate digest-bound qualification and promotion gates.

## Choose how to use Palwarden

**Embedded mode — host and manage the game.** This is the recommended setup.
It runs the game and provides the dashboard and automations described above.

**External mode — monitor a server you already run.** Palwarden collects
performance and player metrics over the server's REST API and can send daily
Discord reports. It does not provide the dashboard, manage the game process,
or back up the world. See the [external setup guide](docker/README.md#quick-start--external-monitor-an-existing-server).

## Web UI at a glance

These screenshots show embedded mode with demo data. Click any image to see it full-size.

| Dashboard | Performance history |
| --- | --- |
| [![Dashboard showing server status and controls](docs/assets/webui/dashboard.png)](docs/assets/webui/dashboard.png) | [![Graphs of server FPS and player counts over time](docs/assets/webui/performance-history.png)](docs/assets/webui/performance-history.png) |
| **Server settings** | **Engine.ini tuning** |
| [![Palworld server settings editor](docs/assets/webui/server-settings.png)](docs/assets/webui/server-settings.png) | [![Engine.ini performance tuning editor](docs/assets/webui/engine-tuning.png)](docs/assets/webui/engine-tuning.png) |
| **Backups and restore** | **Players** |
| [![Backups panel with scheduling and restore controls](docs/assets/webui/backups.png)](docs/assets/webui/backups.png) | [![Players page showing demo player levels, tracked playtime, sessions, and in-game milestones](docs/assets/webui/players.png)](docs/assets/webui/players.png) |

---

## Quick start: host a server

Install Docker Engine and Docker Compose v2 on a Linux `amd64` host. Create a
new directory for the two files below.

### 1. Create `compose.yaml`

Download [`docker/quickstart.compose.yaml`](docker/quickstart.compose.yaml) or copy the block below. Save it as `compose.yaml`:

```yaml
services:
  palwarden:
    image: ghcr.io/rumenblack84/palwarden:latest
    restart: unless-stopped
    stop_grace_period: 120s
    env_file: .env
    ports:
      - "8211:8211/udp"
      - "8088:8088"
    volumes:
      - palworld-server:/opt/palworld/server
      - palworld-saved:/opt/palworld/server/Pal/Saved
      - palwarden-state:/var/lib/palworld
      - palwarden-backups:/opt/palworld/backups
      - palwarden-config-snapshots:/opt/palworld/config-snapshots
      - palwarden-config-backups:/opt/palworld/config-backups
      - palwarden-ops:/var/lib/palwarden-ops

volumes:
  palworld-server:
  palworld-saved:
  palwarden-state:
  palwarden-backups:
  palwarden-config-snapshots:
  palwarden-config-backups:
  palwarden-ops:
```

### 2. Configure `.env`

Download [`docker/quickstart.env.example`](docker/quickstart.env.example) or copy the block below. Save it as `.env` beside `compose.yaml`:

```dotenv
# Copy to .env alongside the quick-start compose.yaml. Keep .env private.
PALWARDEN_MODE=embedded

# Choose a strong, unique game admin password. This also enables local REST.
ADMIN_PASSWORD=

# Recommended: keep the server compatible with Steam clients that auto-update.
# Set false if you prefer to schedule Palworld game updates yourself.
UPDATE_CHECK=true
#UPDATE_CHECK_INTERVAL=1800   # seconds between Steam checks
#UPDATE_WAIT=300              # player notice in seconds before a running server stops
#UPDATE_ON_START=true         # installs the game on first boot; leave true until installed

# Game settings (applied at startup).
#PALWORLD_CFG_SERVER_NAME='My Palworld Server'
#PALWORLD_CFG_SERVER_DESCRIPTION='A private world for friends'
#PALWORLD_CFG_SERVER_PASSWORD=
#PALWORLD_CFG_MAX_PLAYERS=32

# Pin all three for stable dashboard credentials across container recreation.
# Otherwise the dashboard credentials are generated when the container starts.
#WEBUI_USER=admin
#WEBUI_PASSWORD=
#WEBUI_TOKEN=
# To allow dashboard changes from another machine, list the exact hostnames
# or IPs you use in the browser URL (no scheme or port).
#PALWARDEN_WEBUI_ORIGIN_HOSTS=192.168.1.10,palworld.lan

# Discord reports and notifications; does not enable player /wake.
#DISCORD_WEBHOOK=
#DAILY_REPORT_AT=09:00         # UTC

# Initial backup and idle settings. Once saved, use the dashboard to edit them.
#BACKUP_ENABLED=true
#BACKUP_INTERVAL_HOURS=24
#BACKUP_RETENTION_DAYS=14
#BACKUP_KEEP_MIN=3
#IDLE_TIMEOUT=0              # minutes; 0 disables automatic sleep
#KNOCK_ENABLED=false

# Telemetry sampling and retention.
#FPS_SAMPLE_INTERVAL=15       # seconds
#FPS_RETENTION_DAYS=7

# For more settings, see docker/.env.example and the Docker guide. To change
# the host's published ports in this standalone example, edit compose.yaml.
```

Set `ADMIN_PASSWORD` to a strong, unique password. This sets the game's admin
password, not the dashboard login. If you'll manage the server from another
machine, uncomment `PALWARDEN_WEBUI_ORIGIN_HOSTS` and replace the example values
with the hostname or IP you'll type in your browser. Without this setting you
can view the dashboard over the LAN, but saves and other changes are blocked.

### 3. Start the server with Docker Compose

From the directory containing both files, run:

```bash
docker compose pull
docker compose up -d
docker compose logs -f palwarden
```

The first startup downloads the dedicated server through SteamCMD. Once it is
ready, players connect to the host on UDP `8211` by default. Open the dashboard
at `http://<server-ip>:8088/` from a trusted LAN, or at
[http://localhost:8088/](http://localhost:8088/) on the Docker host. See the
[Docker guide](docker/README.md) for web sign-in and advanced configuration.
Keep `.env` out of version control.

**Automatic Palworld updates are enabled in this example.** Steam clients
commonly update before a dedicated server does, leaving players unable to join
until both versions match. Palwarden checks Steam every 30 minutes by default.
When it needs to update a running server, it warns players, saves the world,
and restarts the game after the update. A sleeping server stays asleep. Set
`UPDATE_CHECK=false` if you prefer to schedule game updates yourself.

To **update Palwarden**, back up your world, give players notice, then rerun
`docker compose pull` and `docker compose up -d` during a maintenance window.
Compose replaces the container if the image changed and keeps the named
volumes. Do not use `docker compose down -v` to update. `latest` tracks the
stable release; use a version tag such as `1.0.0` if you want to choose when
the image version changes.

### Optional: let friends wake the server from Discord

The default install does not start a bot. Palwarden `1.0.0` and its matching
Discord bot image are both public on GHCR. Follow the
[pull-only Discord `/wake` setup](docs/discord-bot-setup.md#pull-only-setup-from-the-quick-start)
to add the sidecar without cloning the repository or building an image. This
is separate from the Discord webhook for reports and notifications.

---

## Repository layout

| Path | Contents |
|------|----------|
| `docker/` | Image, Compose stack, configuration template, and s6 services. |
| `sbin/`, `bin/`, `lib/` | Admin commands, settings parser, and shared helpers installed in the image. |
| `webui/` | Management dashboard and live config editors. |
| `docs/` | [Architecture](docs/architecture.md), [tool reference](docs/tools.md), [runbook](docs/palworld-service-runbook.md), and [Discord wake setup](docs/discord-bot-setup.md). |
| `tests/` | Unit, Docker integration, and disposable real-game [test tiers](docs/tools.md#test-tiers). |

## Security notes

- **Never expose the REST API (`8212`) or RCON directly to the Internet.**
  Keep REST private to the container or a trusted network; do not publish it publicly.
- The quick start publishes the dashboard on TCP `8088` on all host interfaces.
  Restrict access to a trusted network and **do not forward `8088` from your
  router**. Dashboard sign-in uses HTTP Basic auth; plain HTTP does not encrypt
  credentials. For encrypted access, use an HTTPS reverse proxy or bind the
  port to `127.0.0.1:8088:8088` and use an SSH tunnel.
- **`/opt/palworld/restore-scratch` must stay `root:root` 0700, under the
  root-owned `/opt/palworld`.** `palworld-restore` copies an archive there and
  validates the copy, because archives in `/opt/palworld/backups` are chowned to
  the service account and are therefore writable by the unprivileged web process.
  Moving it under `/var/lib/palworld` (which that account owns) would let a
  substituted archive be restored while reporting success. The image and entrypoint create
  it correctly; the tool checks the directory **and every ancestor** and refuses
  otherwise — which is why `/opt/palworld` itself must stay `root:root`, and why a
  `chown -R` over it breaks every restore
  ([runbook](docs/palworld-service-runbook.md) §3 and §15).
- Rotate the web password and token together through Compose configuration, then
  reload the tab. See [credential recovery](docs/palworld-service-runbook.md#lost-or-rotating-web-ui-credentials).
- Mutating API requests need `WEBUI_TOKEN` in the **`X-Palwarden-Token`** header
  in addition to Basic auth; Basic alone in the header is refused with `403` by
  design. That header is a **CSRF defence, not a second factor**: any
  Basic-authenticated caller — the UI, or your script — can fetch the value from
  `GET /api/token`, so whoever holds `WEBUI_PASSWORD` can mutate. Nobody is ever
  prompted to type a token. See
  [`docs/tools.md`](docs/tools.md#web-ui-control-plane).
- **Web UI access is not a boundary against the server's own secrets.** The
  editors preload the live config, so anyone who can log in can read
  `AdminPassword` in cleartext. The separate `webui.env` credentials limit blast
  radius in the *other* direction: an in-game admin does not get shell-level
  control.
- Keep deployment credentials and generated config private. Use redacted
  reports and snapshots when sharing diagnostics.
- `notes/` (now under `docs/original-export/`) contains the secret-scan results
  from the original export; review before publishing anywhere new.

---

## Credits & inspiration

`palwarden` builds on two upstream projects; full attribution and license
mapping is in [`CREDITS.md`](CREDITS.md):

- **pelican-eggs/Palworld-Config-Parser-Tool** (AGPL-3.0) — established the
  interface for our config-apply flow. Its prebuilt binary has since been
  replaced by our own Python implementation, so no third-party executable ships
  here.
- **BlinkZer0/Palworld-Dedicated-Server-Config-Creator** (MIT) — forked as
  `webui/PalWorldSettingsEditor.html` with the palwarden live control plane
  integrated (see `CREDITS.md`); its MIT notice is retained at
  `webui/LICENSE.upstream-mit`. The Engine.ini editor and the dashboard are
  first-party AGPL, with only the page shell and form idiom of the former
  derived from that upstream.

Palworld is a trademark of Pocketpair. This tooling is unofficial and not
affiliated with or endorsed by Pocketpair.

---

## License

`palwarden` is licensed under the **GNU Affero General Public License v3.0 or
later** (`AGPL-3.0-or-later`) — see [`LICENSE`](LICENSE). In short: it's free and
open source, you may use, study, modify, and share it, and any distributed or
network-served derivative must stay open under the same license with notices
intact. Bundled upstream components keep their own licenses as noted in
[`CREDITS.md`](CREDITS.md).

Copyright (C) 2026 Brian Grant

---

See the [backlog](docs/backlog.md) for planned improvements.
