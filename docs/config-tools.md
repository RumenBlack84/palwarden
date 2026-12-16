# Palworld config tools

## Settings web UI

The settings editor is served by `palwarden-webui` in embedded mode and published on host loopback by default:

- http://127.0.0.1:8088/PalWorldSettingsEditor.html — the full settings editor,
  wired live to this server (Load Live Config / Save to Server / Save, Apply &
  Restart). A fork of BlinkZer0/Palworld-Dedicated-Server-Config-Creator (MIT;
  see CREDITS.md) with the palwarden control plane integrated. Opened as a
  local file instead, it behaves as the plain offline generate/copy editor —
  the live controls only appear when served over HTTP.

Use an SSH tunnel from your workstation:

ssh -L 8088:127.0.0.1:8088 <docker-host>

Then browse to:

http://127.0.0.1:8088/PalWorldSettingsEditor.html

Current config files are exposed read-only via the same local-only server:

- http://127.0.0.1:8088/current/PalWorldSettings.ini
- http://127.0.0.1:8088/current/PalWorldSettings.pretty.ini

In live mode only *changed* settings are sent, and the fields the page can
never save (passwords, the REST API keys, `CrossplayPlatforms`) are hidden. **Save to server** enqueues a `settings_save` job: `palwarden-jobd`
validates every key and value against the live config's own shapes (the same
resolver `palworld-config-parser` uses at apply time), refuses the password
keys and the REST API keys (`RESTAPIEnabled`/`RESTAPIPort` are how palwarden
itself manages the server; they stay driven by `ADMIN_PASSWORD` /
`PALWORLD_REST_PORT` in `settings.env`), and merge-writes
`/var/lib/palworld/settings-overrides.env`
(on the `palwarden-state` volume so it survives recreation). **Save, apply and restart**
(`settings_save_apply_restart`) additionally runs
`palworld-graceful-restart --apply-config`, which applies the file in the
window where the server is fully stopped — applying while it runs is lost
work, because the game rewrites its config from memory as it exits. The overrides file is applied *after*
`settings.env` on every apply — including the container's boot-time apply — so a
value saved in the browser wins over its `PALWORLD_CFG_*` variable and is
re-asserted on every start.

## Parser CLI

The image ships the first-party `palworld-config-parser`, compatible with the
upstream parser's environment interface. For embedded deployments, set
`PALWORLD_CFG_*` values in the Compose `.env` and recreate in a maintenance
window to render them at startup. In the editor, use **Save, Apply & Restart**
so the settings are applied only after the game stops. Do not apply directly
while it is running; Palworld can overwrite the changes on exit.

The wrapper backs up the current config to:

- /opt/palworld/config-backups/

Common variables:

SERVER_NAME="Yggdrasil Palworld"
SERVER_DESCRIPTION="Yggdrasil dedicated Palworld server"
MAX_PLAYERS=32
PUBLIC_IP=""
SERVER_PORT=8211
REST_API_ENABLED=True
REST_API_PORT=8212
ADMIN_PASSWORD="set-this-before-enabling-api"
RCON_ENABLE=False

Do not expose REST API or RCON directly to the Internet.

## REST API helpers

These helpers use /etc/palworld/settings.env and HTTP Basic Auth username `admin` with ADMIN_PASSWORD.
They do not use SERVER_PASSWORD; that is only the player join password.

Save world:

docker compose exec palwarden palworld-api-save

For an embedded server, use the supervised lifecycle wrappers below. They
send SIGINT via s6 to save on exit. The raw REST shutdown endpoint does not
hold the s6 service down and is not a substitute for this procedure.

```bash
docker compose exec palwarden palworld-graceful-stop
docker compose exec palwarden palworld-graceful-restart
```

Important: Palworld REST API authentication uses ADMIN_PASSWORD, not SERVER_PASSWORD. If ADMIN_PASSWORD is blank in the live PalWorldSettings.ini, API helpers cannot authenticate.

## Update helper behavior

/usr/local/sbin/palworld-update now checks Steam public branch buildid before stopping the server.

Default behavior:

docker compose exec palwarden palworld-update

- If local buildid matches remote buildid, it prints "no Palworld update available" and exits 0.
- It does not stop or restart the embedded game service when no update is available.
- It does not post Discord no-op messages by default, which makes it safe for recurring scheduled checks.

Check-only mode:

docker compose exec palwarden palworld-update --check

- Exits 0 if no update is available.
- Exits 10 if an update is available.
- Does not stop or update the server.

Optional no-op notification:

docker compose exec palwarden palworld-update --notify-no-update

Update path when a new build exists:

- Posts Discord update-detected notification.
- Stops the embedded service via s6 when it is running.
- Runs SteamCMD `app_update 2394010` (with `validate` only if requested).
- Starts the game service again if it was active before update.
- Waits for service/API readiness and posts completion/failure notifications.

## Backup panel

The browser page for the world-save archives is installed alongside the editors:

- /opt/palworld/tools/config-webui/backups.html
- http://127.0.0.1:8088/backups.html

It lists the archives (name, size, UTC date) with Download, Restore and Delete per
row, creates a backup, imports an uploaded archive in two steps (stage, then a
separate import job), and edits the scheduled-backup settings. Every mutation is a
job run by `palwarden-jobd`; the page itself only ever talks to the HTTP API.
Delete asks for **two** confirmations after the row button, because it is the one
action in the control plane with no undo, and Cancel is the default-focused control
in both dialogs.

## Engine.ini performance tuning helper

A curated Engine.ini performance editor is installed next to the server-settings editor:

- /opt/palworld/tools/config-webui/EngineIniPerformanceEditor.html

Open it through the same SSH tunnel / web UI service:

- http://127.0.0.1:8088/EngineIniPerformanceEditor.html

Read-only current Engine.ini references are exposed at:

- http://127.0.0.1:8088/current/Engine.ini
- http://127.0.0.1:8088/current/Engine.pretty.ini

The editor manages curated performance levers such as NetServerMaxTickRate,
client bandwidth, and streaming options. Use **Save, Apply & Restart** for a
live change; the worker applies it in the stopped window. For an already
staged profile, the equivalent in the owning Compose project is:

```bash
docker compose exec palwarden palworld-graceful-restart --apply-engine
```

Wrapper:

- /usr/local/sbin/palworld-engine-config

State/template file:

- /etc/palworld/engine.env

Backups are written to:

- /opt/palworld/config-backups/Engine.ini.<timestamp>

A readable copy is written to:

- /opt/palworld/server/Pal/Saved/Config/LinuxServer/Engine.pretty.ini

Notes:

- The default `/etc/palworld/engine.env` is a commented template and applies no changes until values are uncommented.
- Engine.ini changes require a Palworld service restart to take effect.
- The supervised restart normally saves and sends a timed shutdown over local REST. If REST is unavailable before shutdown is requested, it falls back to SIGINT without player notice.
- Treat high tick-rate presets as experimental; use the FPS history/graph tooling to verify impact.


Engine.ini status and rollback:

```bash
docker compose exec palwarden palworld-engine-config status
docker compose exec palwarden palworld-engine-config status --check
docker compose exec palwarden palworld-engine-config rollback --list
docker compose exec palwarden palworld-engine-config rollback --dry-run Engine.ini.20260710T182037Z
docker compose exec palwarden palworld-engine-config rollback Engine.ini.20260710T182037Z
```

Status prints managed Engine.ini values, nearest/exact profile match, and the latest backup. `status --check` compares live Engine.ini managed values against `/etc/palworld/engine.env` and exits nonzero if values are missing or drifted. Rollback restores a selected backup, saves the current Engine.ini as a pre-rollback backup, regenerates Engine.pretty.ini, records an FPS event marker, and reminds the operator to run a graceful restart. Rollback does not restart the server automatically.

## FPS event markers

The FPS telemetry database supports event markers for graph/report context.

Manual marker:

```bash
docker compose exec palwarden palworld-fps mark "Applied Balanced 60 TPS Engine.ini profile" --category config --details "optional details"
```

List markers:

```bash
docker compose exec palwarden palworld-fps events --window 24h
docker compose exec palwarden palworld-fps events --window 7d --json
```

Reports and graphs include recent markers:

```bash
docker compose exec palwarden palworld-fps report --window 24h --graph /tmp/palworld-fps.png
docker compose exec palwarden palworld-fps discord --window 24h --dry-run
```

Integrated automatic markers are currently added for:

- Engine.ini performance config apply
- PalWorldSettings.ini config apply
- graceful restart requested/completed
- Palworld update detected/completed

Markers are stored in `/var/lib/palworld/metrics.sqlite3` table `fps_events` and are not posted to Discord by themselves. They appear in reports/graphs when those reports are generated.


Compare FPS around an event marker:

```bash
docker compose exec palwarden palworld-fps compare --mark "Balanced 60 TPS" --before 1h --after 1h
docker compose exec palwarden palworld-fps compare --mark "graceful restart completed" --before 30m --after 30m --json
```

FPS graphs now include a second player-count panel below the FPS panel. This helps distinguish server-performance dips from player-load effects.

## Config snapshots

Create a labeled snapshot of current Palworld config and operational state:

```bash
docker compose exec palwarden palworld-config-snapshot create "balanced-60-tps-post-restart"
docker compose exec palwarden palworld-config-snapshot list
```

Snapshots are written under:

- `/opt/palworld/config-snapshots/`

Each snapshot includes:

- `Engine.ini`
- `Engine.pretty.ini`
- `PalWorldSettings.ini`
- `PalWorldSettings.pretty.ini`
- `engine.env`
- `settings.env.redacted` with passwords/tokens/webhooks redacted
- `engine-status.txt`
- `fps-report.txt`
- `fps-report.json`
- `events-24h.txt`
- `service-status.txt`
- `api-metrics.json`
- `buildid.txt`
- `manifest.json`

Snapshot creation records a quiet FPS event marker by default. Use `--no-mark` for test snapshots.

## Daily health report

Read-only health report helper:

```bash
docker compose exec palwarden palworld-health-report report
docker compose exec palwarden palworld-health-report report --json
docker compose exec palwarden palworld-health-report report --graph /tmp/palworld-health-fps.png --window 24h
docker compose exec palwarden palworld-health-report discord --dry-run --window 24h
docker compose exec palwarden palworld-health-report discord --window 24h
```

The report includes service state, API/live player state, all FPS windows from the FPS report, player averages/max, Engine.ini profile and drift status, latest backup, latest snapshot, Steam buildid, disk usage, and recent event markers. The Discord mode attaches the same FPS/player-count graph generated by `palworld-fps`.

The `daily-report` s6 service uses this helper for scheduled Discord reports.

The report is read-only. It does not apply config, restart services, write snapshots, or mutate telemetry beyond reading the existing FPS database.

